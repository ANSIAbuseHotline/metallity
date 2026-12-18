#import "AppletHelp.h"
#import <CoreFoundation/CoreFoundation.h>
#include "HelpProbe.h"
#include <math.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *trim(NSString *text)
{
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSArray<NSString *> *words(NSString *text)
{
    NSMutableArray *result=[NSMutableArray new];
    for(NSString *word in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
        if(word.length)[result addObject:word];
    return result;
}

static BOOL validName(NSString *name)
{
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        invalid=[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"] invertedSet];
    });
    return name.length>0&&name.length<=64&&![name hasPrefix:@"-"]&&
           [name rangeOfCharacterFromSet:invalid].location==NSNotFound;
}

static NSString *runHelp(NSString *path,NSString *name,double deadline)
{
    char output[HelpOutputLimit];
    size_t length;
    deadline=MIN(deadline,helpMonotonicTime()+0.65);
    const char *option=name.UTF8String;
    if(readAppletHelp(path.fileSystemRepresentation,option,deadline,output,sizeof(output),&length)!=0)return nil;
    return [[NSString alloc]initWithBytes:output length:length encoding:NSUTF8StringEncoding];
}

static NSDictionary *readOption(NSString *path,NSString *name,NSString *control,double deadline)
{
    NSString *help=runHelp(path,name,deadline);
    if(!help)return nil;
    NSMutableDictionary *result=[@{@"name":name,@"control":control} mutableCopy];
    NSSet *keys=[NSSet setWithArray:@[@"label",@"unit",@"minimum",@"maximum",@"default",@"choices",@"choice-labels",@"range",@"extensions",@"directories"]];
    BOOL found=NO;
    NSString *flag=[@"--" stringByAppendingString:name];
    for(NSString *line in [help componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]){
        NSString *text=trim(line);
        if([text hasPrefix:@"--"]){
            if(found)break;
            found=[[words(text) firstObject] isEqual:flag];
            continue;
        }
        if(!found||!text.length)continue;
        NSRange end=[text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@" :\t"]];
        if(end.location==NSNotFound)continue;
        NSString *key=[[text substringToIndex:end.location] lowercaseString];
        if(![keys containsObject:key])continue;
        NSString *value=trim([text substringFromIndex:end.location+1]);
        if([value hasPrefix:@":"])value=trim([value substringFromIndex:1]);
        if(value.length)result[key]=value;
    }
    if(!found)return nil;
    if(!result[@"label"])result[@"label"]=name;
    if([control isEqual:@"SLIDER"]){
        for(NSString *key in @[@"minimum",@"maximum",@"default"]){
            NSString *value=result[key];
            if(!value)continue;
            NSScanner *scanner=[NSScanner scannerWithString:value];
            scanner.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            double numeric;
            if(![scanner scanDouble:&numeric]||!scanner.isAtEnd||!isfinite(numeric))return nil;
            result[key]=@(numeric);
        }
        NSNumber *min=result[@"minimum"],*max=result[@"maximum"];
        if(!min||!max||min.doubleValue>max.doubleValue)return nil;
        double initial=result[@"default"]?[result[@"default"] doubleValue]:min.doubleValue;
        result[@"default"]=@(MAX(min.doubleValue,MIN(max.doubleValue,initial)));
    }else if([control isEqual:@"ANSISELECT"]||[control isEqual:@"DROPDOWN"]){
        NSMutableArray *choices=[NSMutableArray new];
        for(NSString *choice in [result[@"choices"] componentsSeparatedByString:@","]){
            NSString *value=trim(choice);
            if(value.length&&![choices containsObject:value])[choices addObject:value];
        }
        if(!choices.count)return nil;
        result[@"choices"]=choices;
        if([control isEqual:@"DROPDOWN"]&&result[@"choice-labels"]){
            NSMutableArray *labels=[NSMutableArray new];
            for(NSString *part in [result[@"choice-labels"] componentsSeparatedByString:@","]){
                NSString *label=trim(part);
                if(!label.length||[labels containsObject:label])return nil;
                [labels addObject:label];
            }
            if(labels.count!=choices.count)return nil;
            result[@"choice-labels"]=labels;
        }
        if(![choices containsObject:result[@"default"]?:@""])result[@"default"]=choices.firstObject;
    }else if([control isEqual:@"FILES"]){
        NSMutableArray *extensions=[NSMutableArray new];
        for(NSString *part in [result[@"extensions"] componentsSeparatedByString:@","]){
            NSString *extension=trim(part).lowercaseString;
            if(validName(extension)&&![extensions containsObject:extension])[extensions addObject:extension];
        }
        result[@"extensions"]=extensions;
        result[@"directories"]=@([@[@"true",@"yes",@"on",@"1"] containsObject:[result[@"directories"] lowercaseString]?:@""]);
    }else{
        result[@"default"]=@([@[@"true",@"yes",@"on",@"1"] containsObject:[result[@"default"] lowercaseString]?:@""]);
    }
    return result;
}

static NSArray *discoverOptions(NSString *path, NSMutableDictionary *versions)
{
    double deadline=helpMonotonicTime()+2.25;
    NSString *help=runHelp(path,nil,deadline);
    if(!help)return nil;

    if([help rangeOfString:@"termhost" options:NSCaseInsensitiveSearch].location==NSNotFound)return @[];

    NSArray<NSString *> *lines=[help componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    NSUInteger first=0;
    BOOL hasHeading=NO;
    for(NSUInteger i=0;i<lines.count;i++){
        if([trim(lines[i]).lowercaseString hasPrefix:@"termhost compatibility"]){
            hasHeading=YES;
            first=i+1;
            break;
        }
    }

    NSMutableArray *options=[NSMutableArray new];
    BOOL reportsVersion=NO;
    NSMutableSet *seen=[NSMutableSet new];
    NSArray *controls=@[@"SLIDER",@"ANSISELECT",@"DROPDOWN",@"CHECKBOX",@"FILES"];
    for(NSUInteger i=first;i<lines.count;i++){
        NSArray *fields=words(trim(lines[i]));
        if(fields.count!=2||!validName(fields[0])||!validName(fields[1])){
            if(hasHeading&&seen.count)break;
            continue;
        }
        NSString *name=fields[0],*control=[fields[1] uppercaseString];
        if([name isEqual:@"version"]){
            if(hasHeading && [control isEqual:@"READONLY"])reportsVersion=YES;
            continue;
        }
        if(![controls containsObject:control]||[seen containsObject:name])continue;
        [seen addObject:name];
        if(seen.count>16)break;
        NSDictionary *option=readOption(path,name,control,deadline);
        if(!option)return nil;
        if([control isEqual:@"SLIDER"]&&option[@"range"]){
            NSArray *names=words(option[@"range"]);
            if(names.count!=2||!validName(names[0])||!validName(names[1])||
               [names[0] isEqual:names[1]]||[names containsObject:name])return nil;
            NSDictionary *lower=readOption(path,names[0],@"SLIDER",deadline);
            NSDictionary *upper=readOption(path,names[1],@"SLIDER",deadline);
            if(!lower||!upper||[lower[@"minimum"] doubleValue]>[upper[@"maximum"] doubleValue])return nil;
            NSMutableDictionary *withRange=[option mutableCopy];
            withRange[@"range"]=@[lower,upper];
            option=withRange;
        }
        [options addObject:option];
    }
    // Optional metadata must never consume a control slot or delay control discovery.
    if(reportsVersion){
        NSString *value=trim(runHelp(path,@"--version",deadline));
        NSCharacterSet *invalid=[[NSCharacterSet characterSetWithCharactersInString:
            @"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+"] invertedSet];
        if(value.length && value.length<=32 && [value rangeOfCharacterFromSet:invalid].location==NSNotFound
           && [value rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location!=NSNotFound)
            versions[path]=value;
    }
    return options;
}

static NSString *signature(NSString *path)
{
    struct stat info;
    if(stat(path.fileSystemRepresentation,&info)||!S_ISREG(info.st_mode)||access(path.fileSystemRepresentation,X_OK))return nil;
    return [NSString stringWithFormat:@"%llu/%llu/%lld/%lld.%ld/%lld.%ld",
            (unsigned long long)info.st_dev,(unsigned long long)info.st_ino,(long long)info.st_size,
            (long long)info.st_mtimespec.tv_sec,info.st_mtimespec.tv_nsec,
            (long long)info.st_ctimespec.tv_sec,info.st_ctimespec.tv_nsec];
}

static void waitForParameters(dispatch_semaphore_t done,NSWindow *owner)
{
    if(!owner){dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);return;}
    const double showAt=helpMonotonicTime()+0.18;
    NSPanel *panel=nil;
    NSProgressIndicator *spinner=nil;
    NSModalSession session=NULL;
    while(dispatch_semaphore_wait(done,DISPATCH_TIME_NOW)!=0){
        @autoreleasepool {
            if(!panel&&helpMonotonicTime()>=showAt){
                panel=[[NSPanel alloc]initWithContentRect:NSMakeRect(0,0,304,78)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreBuffered defer:NO];
                panel.title=@"Metallity";
                panel.releasedWhenClosed=NO;
                if(owner.styleMask&NSWindowStyleMaskFullScreen)
                    panel.collectionBehavior=NSWindowCollectionBehaviorFullScreenAuxiliary;
                if(owner.isVisible){
                    NSRect parent=owner.frame;
                    [panel setFrameOrigin:NSMakePoint(NSMidX(parent)-NSWidth(panel.frame)/2,
                                                      NSMidY(parent)-NSHeight(panel.frame)/2)];
                }else [panel center];
                spinner=[[NSProgressIndicator alloc]initWithFrame:NSMakeRect(22,27,24,24)];
                spinner.style=NSProgressIndicatorStyleSpinning;
                spinner.indeterminate=YES;
                [panel.contentView addSubview:spinner];
                NSTextField *label=[NSTextField labelWithString:@"Loading applet parameters…"];
                label.frame=NSMakeRect(58,28,230,21);
                [panel.contentView addSubview:label];
                [panel makeKeyAndOrderFront:nil];
                session=[NSApp beginModalSessionForWindow:panel];
                [spinner startAnimation:nil];
            }
            if(session)[NSApp runModalSession:session];
            // Keep PTY drain and the settings redraw timer active without opening a
            // second interactive modal loop while the worker is reading help.
            CFRunLoopRunInMode((__bridge CFStringRef)NSModalPanelRunLoopMode,0.01,false);
            if(!session)[NSThread sleepForTimeInterval:0.005];
        }
    }
    if(session)[NSApp endModalSession:session];
    [spinner stopAnimation:nil];
    [panel orderOut:nil];
    [panel close];
}

@implementation AppletHelp {
    NSMutableDictionary *_cache;
    NSMutableDictionary *_attempts;
    NSString *_cachePath;
}

-(instancetype)init
{
    if((self=[super init])){
        NSString *directory=[NSHomeDirectory() stringByAppendingPathComponent:@".config/termhost"];
        _cachePath=[directory stringByAppendingPathComponent:@"applet-parameters.plist"];
        _cache=[NSMutableDictionary new];
        _attempts=[NSMutableDictionary new];
        NSDictionary *stored=[NSDictionary dictionaryWithContentsOfFile:_cachePath];
        if([stored[@"version"] isEqual:@3]&&[stored[@"applets"] isKindOfClass:NSDictionary.class])
            [_cache addEntriesFromDictionary:stored[@"applets"]];
    }
    return self;
}

-(NSString *)versionForPath:(NSString *)path
{
    if(!path)return nil;
    NSDictionary *entry=_cache[path];
    if(![entry[@"signature"] isEqual:signature(path)])return nil;
    id value=entry[@"toyVersion"];
    return [value isKindOfClass:NSString.class]?value:nil;
}

-(NSDictionary<NSString *,NSArray<NSDictionary *> *> *)parametersForPaths:(NSArray<NSString *> *)paths
                                                                    window:(NSWindow *)window
{
    NSMutableDictionary *results=[NSMutableDictionary new],*pending=[NSMutableDictionary new];
    for(id path in paths){
        if(![path isKindOfClass:NSString.class])continue;
        NSString *current=signature(path);
        if(!current)continue;
        NSDictionary *entry=_cache[path];
        if(entry[@"toyVersion"]&&[entry[@"signature"] isEqual:current]&&[entry[@"options"] isKindOfClass:NSArray.class])
            results[path]=entry[@"options"];
        else if(![_attempts[path] isEqual:current])pending[path]=current;
    }
    if(!pending.count)return results;

    NSMutableDictionary *versions=[NSMutableDictionary new];
    NSMutableDictionary *discovered=[NSMutableDictionary new];
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        for(NSString *path in pending){
            @autoreleasepool {
                NSArray *options=discoverOptions(path,versions);
                if(options&&[signature(path) isEqual:pending[path]])discovered[path]=options;
            }
        }
        dispatch_semaphore_signal(done);
    });
    waitForParameters(done,window);
    [_attempts addEntriesFromDictionary:pending];
    for(NSString *path in discovered)
        _cache[path]=@{@"signature":pending[path],@"options":discovered[path],@"toyVersion":versions[path]?:@""};
    if(discovered.count){
        [results addEntriesFromDictionary:discovered];
        NSFileManager *files=NSFileManager.defaultManager;
        [files createDirectoryAtPath:_cachePath.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@(0700)} error:NULL];
        NSData *data=[NSPropertyListSerialization dataWithPropertyList:@{@"version":@3,@"applets":_cache}
                format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        if(![data writeToFile:_cachePath atomically:YES])NSLog(@"Could not save applet parameter cache");
    }
    return results;
}
@end
