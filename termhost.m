#import <Cocoa/Cocoa.h>
#import "AppletHelp.h"
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#include <util.h>
#include <poll.h>
#include <time.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <locale.h>
#include <wchar.h>
#include <simd/simd.h>

enum { MaxPanes = 8 };

typedef struct { uint32_t ch,fg,bg; } Cell;
typedef struct { vector_float2 pos,uv; vector_float4 color; } Vertex;
static uint32_t rgb(int r,int g,int b){return (r<<16)|(g<<8)|b;}
static uint32_t palette(int n){static uint32_t p[]={0,0xaa0000,0x00aa00,0xaa5500,0x0000aa,0xaa00aa,0x00aaaa,0xaaaaaa,0x555555,0xff5555,0x55ff55,0xffff55,0x5555ff,0xff55ff,0x55ffff,0xffffff}; if(n<0)return 0;if(n<16)return p[n];if(n<232){n-=16;int v[]={0,95,135,175,215,255};return rgb(v[n/36],v[n/6%6],v[n%6]);}int v=8+10*MIN(n-232,23);return rgb(v,v,v);}
@interface Term:NSObject { @public int w,h,x,y,sx,sy,fd; pid_t pid; Cell *cells; uint32_t fg,bg,utf; int need,state; BOOL bold,reverse,wrap; NSMutableString *seq; NSString *name; NSArray<NSString*> *command; double retryAt,lastRX,respawnAt; NSUInteger generation, failures; NSData *promptBytes; NSUInteger promptMatch; BOOL promptReady; NSData *typing; NSUInteger typingIndex; double typeAt; uint64_t received; double caressAt,caressStart,caressDuration; int caressLeft,caressX,caressY,caressDX,caressDY; BOOL caressDown, liveCopy, mouseDragReporting, mouseSGR; }
@property(nonatomic,strong) NSMutableDictionary *liveValues,*sessionValues;
-(const Cell *)displayCells;
-(instancetype)initWithName:(NSString*)n;
-(void)resize:(int)ww height:(int)hh;
-(void)start:(NSArray<NSString*>*)args;
-(void)stop;
-(void)drain;
-(void)feed:(const unsigned char*)b count:(size_t)n;
@end
static int drainChunks=4;
static double nowSeconds(void){return NSProcessInfo.processInfo.systemUptime;}
@implementation Term {
 NSMutableData *lastFrame;
 BOOL irisOutput,rcOutput,paintingFrame;
}

// The PTY can split a frame (or an escape sequence) across several pump ticks.
// Both the ANSI parser and the renderer run on the main thread.
-(const Cell *)displayCells {
 return paintingFrame?(const Cell *)lastFrame.bytes:cells;
}
-(void)beginAppletFrame {
 if(!cells||paintingFrame)return;
 NSUInteger bytes=(NSUInteger)w*h*sizeof(Cell);
 if(!lastFrame)lastFrame=[NSMutableData dataWithLength:bytes];
 else if(lastFrame.length!=bytes)lastFrame.length=bytes;
 if(!lastFrame)return;
 memcpy(lastFrame.mutableBytes,cells,bytes);
 paintingFrame=YES;
}
-(instancetype)initWithName:(NSString*)n {if((self=[super init])){name=n;fd=-1;fg=0xaaaaaa;seq=[NSMutableString new];wrap=YES;}return self;}
-(Cell)blank{return (Cell){32,fg,bg};}
-(void)clear {for(int i=0;i<w*h;i++)cells[i]=[self blank];}
-(void)resize:(int)ww height:(int)hh {ww=MAX(1,ww);hh=MAX(1,hh);if(w==ww&&h==hh)return;Cell *old=cells;
 if(paintingFrame){
  memcpy(old,lastFrame.bytes,(size_t)w*h*sizeof(Cell));
  paintingFrame=NO;
 }
 int ow=w,oh=h;w=ww;h=hh;cells=calloc((size_t)w*h,sizeof(Cell));if(!cells){NSLog(@"Grid allocation failed");abort();}[self clear];if(old)for(int j=0;j<MIN(h,oh);j++)memcpy(cells+j*w,old+j*ow,MIN(w,ow)*sizeof(Cell));free(old);x=MIN(x,w-1);y=MIN(y,h-1);if(fd>=0){struct winsize z={(unsigned short)h,(unsigned short)w,0,0};ioctl(fd,TIOCSWINSZ,&z);}}
-(void)stop {generation++; promptMatch=0;promptReady=NO;typing=nil;typingIndex=0;mouseDragReporting=mouseSGR=NO; if(fd>=0){close(fd);fd=-1;} if(pid>0){pid_t old=pid;pid=0;kill(-old,SIGKILL);kill(old,SIGKILL);pid_t reaped;
 do{reaped=waitpid(old,NULL,WNOHANG);}while(reaped<0&&errno==EINTR);
 if(reaped==0){
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
   while(waitpid(old,NULL,0)<0&&errno==EINTR){}
  });
 }
 }}
-(void)dealloc {[self stop];free(cells);}
-(void)start:(NSArray<NSString*>*)args {
 [self stop];
 irisOutput=[name isEqual:@"irisweave"];
 rcOutput=[name isEqual:@"rc2"];
 paintingFrame=NO;
 lastFrame=nil;
 command=[args copy]; fg=0xaaaaaa;bg=0;x=y=sx=sy=state=need=0;utf=0;[seq setString:@""];bold=reverse=NO;wrap=YES;[self clear];
 char **av=calloc(args.count+1,sizeof(char*));for(NSUInteger i=0;i<args.count;i++)av[i]=strdup(args[i].fileSystemRepresentation);
 struct winsize z={(unsigned short)h,(unsigned short)w,0,0};int master=-1;pid=forkpty(&master,NULL,NULL,&z);int saved=errno;if(pid==0){execv(av[0],av);_exit(127);}for(NSUInteger i=0;i<args.count;i++)free(av[i]);free(av);
 if(pid<0){pid=0;if(master>=0)close(master);retryAt=nowSeconds()+MIN(60.0,pow(2,MIN(++failures,6)));NSLog(@"%@ forkpty failed: %s",name,strerror(saved));return;}
 fd=master;fcntl(fd,F_SETFL,fcntl(fd,F_GETFL)|O_NONBLOCK);fcntl(fd,F_SETFD,FD_CLOEXEC);lastRX=nowSeconds();retryAt=0;NSLog(@"APPLET START %@ pid=%d",name,pid);
}
-(void)drain {
 if(fd<0)return;struct pollfd p={fd,POLLIN,0};if(poll(&p,1,0)<=0)return;
 unsigned char b[4096];for(int i=0;i<drainChunks;i++){ssize_t n=read(fd,b,sizeof b);if(n>0){received+=n;lastRX=nowSeconds();failures=0;[self feed:b count:n];if(promptBytes.length){
  const unsigned char *prompt=promptBytes.bytes;
  for(ssize_t k=0;k<n;k++){
   if(b[k]==prompt[promptMatch]){
    if(++promptMatch==promptBytes.length){promptReady=YES;promptMatch=0;}
   }else promptMatch=b[k]==prompt[0]?1:0;
  }
 }continue;}if(n<0&&(errno==EAGAIN||errno==EINTR))break;
 [self stop];retryAt=nowSeconds()+MIN(60.0,pow(2,MIN(++failures,6)));break;}
}
-(void)line {x=0;if(++y>=h){memmove(cells,cells+w,(h-1)*w*sizeof(Cell));for(int i=(h-1)*w;i<h*w;i++)cells[i]=[self blank];y=h-1;}}
-(void)put:(uint32_t)c {if(x>=w){if(wrap)[self line];else x=w-1;}uint32_t f=fg;if(bold&&f==0xaaaaaa)f=0xffffff;cells[y*w+x++]=(Cell){c,reverse?bg:f,reverse?f:bg};int cw=wcwidth((wchar_t)c);if(cw==2&&x<w)cells[y*w+x++]=(Cell){0,fg,bg};}
-(void)csi:(char)c {
 if(rcOutput&&(c=='h'||c=='l')&&[seq isEqual:@"?2026"]){
  if(c=='h')[self beginAppletFrame];else paintingFrame=NO;
  return;
 }
 if(irisOutput){
  if(c=='J'&&[seq isEqual:@"2"])[self beginAppletFrame];
  else if(c=='m'&&paintingFrame&&[seq isEqual:@"0"])paintingFrame=NO;
 }
 NSString *s=[seq stringByReplacingOccurrencesOfString:@":" withString:@";"];BOOL priv=[s hasPrefix:@"?"];if(priv)s=[s substringFromIndex:1];NSArray *a=[s componentsSeparatedByString:@";"];int p=[a[0] intValue],q=a.count>1?[a[1] intValue]:0,n=MAX(1,p);switch(c){case 'H':case 'f':y=MAX(0,MIN(h-1,n-1));x=MAX(0,MIN(w-1,MAX(1,q)-1));break;case 'A':y=MAX(0,y-n);break;case 'B':y=MIN(h-1,y+n);break;case 'C':x=MIN(w-1,x+n);break;case 'D':x=MAX(0,x-n);break;case 'G':x=MIN(w-1,n-1);break;case 'd':y=MIN(h-1,n-1);break;case 'J':if(p==2||p==3)[self clear];else {int k=MIN(w*h-1,y*w+x);for(int i=p==1?0:k;i<(p==1?k+1:w*h);i++)cells[i]=[self blank];}break;case 'K':for(int i=p==0?MIN(x,w):0;i<(p==1?MIN(x+1,w):w);i++)cells[y*w+i]=[self blank];break;case 's':sx=x;sy=y;break;case 'u':x=MIN(sx,w-1);y=MIN(sy,h-1);break;case 'h':case 'l':if(priv)for(NSString *mode in a){
 int number=mode.intValue;
 if(number==1002)mouseDragReporting=c=='h';
 if(number==1006)mouseSGR=c=='h';
 }if(priv&&p==7)wrap=c=='h';if(priv&&(p==1049||p==47)){[self clear];x=y=0;}break;case 'm':for(NSUInteger i=0;i<a.count;i++){int k=[a[i] intValue];if(k==0){fg=0xaaaaaa;bg=0;bold=reverse=NO;}else if(k==1)bold=YES;else if(k==22)bold=NO;else if(k==7)reverse=YES;else if(k==27)reverse=NO;else if(k==39)fg=0xaaaaaa;else if(k==49)bg=0;else if(k>=30&&k<=37)fg=palette(k-30);else if(k>=40&&k<=47)bg=palette(k-40);else if(k>=90&&k<=97)fg=palette(k-90+8);else if(k>=100&&k<=107)bg=palette(k-100+8);else if((k==38||k==48)&&i+1<a.count){uint32_t col=0;int mode=[a[++i] intValue];if(mode==5&&i+1<a.count)col=palette([a[++i] intValue]);else if(mode==2&&i+3<a.count){int r=[a[++i] intValue],g=[a[++i] intValue],b=[a[++i] intValue];col=rgb(r,g,b);}if(k==38)fg=col;else bg=col;}}break;}}
-(void)feed:(const unsigned char*)b count:(size_t)n {for(size_t i=0;i<n;i++){unsigned char c=b[i];if(state==3){if(c==7)state=0;else if(c==27)state=4;continue;}if(state==4){state=c=='\\'?0:3;continue;}if(state==5){state=0;continue;}if(state==1){state=0;if(c=='['){state=2;[seq setString:@""];}else if(c==']'||c=='P'||c=='_')state=3;else if(c=='('||c==')')state=5;else if(c=='7'){sx=x;sy=y;}else if(c=='8'){x=MIN(sx,w-1);y=MIN(sy,h-1);}else if(c=='c'){[self clear];x=y=0;mouseDragReporting=mouseSGR=NO;}continue;}if(state==2){if(c>=0x40&&c<=0x7e){[self csi:c];state=0;}else if(seq.length<128)[seq appendFormat:@"%c",c];continue;}if(need){if((c&0xc0)==0x80){utf=(utf<<6)|(c&63);if(!--need)[self put:utf];continue;}need=0;}if(c==27){state=1;continue;}if(c==13){x=0;continue;}if(c==10){int xx=x;[self line];x=MIN(xx,w-1);continue;}if(c==8){x=MAX(0,x-1);continue;}if(c==9){x=MIN(w-1,(x+8)&~7);continue;}if(c<32||c==127)continue;if(c<128)[self put:c];else if((c&0xe0)==0xc0){utf=c&31;need=1;}else if((c&0xf0)==0xe0){utf=c&15;need=2;}else if((c&0xf8)==0xf0){utf=c&7;need=3;}}}
@end
@protocol TermhostSyphonPublisher <NSObject>
-(instancetype)initWithName:(NSString *)name device:(id<MTLDevice>)device options:(NSDictionary *)options;
@property(nonatomic,readonly) BOOL hasClients;
-(void)publishFrameTexture:(id<MTLTexture>)texture onCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
               imageRegion:(NSRect)region flipped:(BOOL)flipped;
-(void)stop;
@end

#include <sys/socket.h>
#include <netinet/in.h>

// Integer cell geometry shared by the preview, PTYs and hit testing.
typedef struct {
 int x,y,w,h,first,second,term;
 int vertical; // vertical separator
 double ratio;
} Tile;
typedef struct { Tile t[2*MaxPanes-1]; int used; } Mosaic;

static int leaf(Mosaic *m,int term){
 int i=m->used++;
 m->t[i]=(Tile){.term=term,.first=-1,.second=-1};
 return i;
}
static void divideTile(Mosaic *m,int i,int vertical,int a,int b,double ratio){
 m->t[i]=(Tile){.term=-1,.vertical=vertical,.first=a,.second=b,.ratio=ratio};
}
static int minExtent(Mosaic *m,int i,int axis){
 Tile p=m->t[i];
 if(p.first<0)return 1;
 int a=minExtent(m,p.first,axis),b=minExtent(m,p.second,axis);
 return p.vertical==axis?a+b:(a>b?a:b);
}
static void placeTiles(Mosaic *m,int i,int x,int y,int w,int h){
 Tile *p=&m->t[i];
 p->x=x;p->y=y;p->w=w;p->h=h;
 if(p->first<0)return;
 int v=p->vertical,a=p->first,b=p->second,n=v?w:h;
 int lo=minExtent(m,a,v),hi=n-minExtent(m,b,v);
 int k=(int)round(n*p->ratio);
 if(k<lo)k=lo;
 if(k>hi)k=hi;
 placeTiles(m,a,x,y,v?k:w,v?h:k);
 placeTiles(m,b,x+(v?k:0),y+(v?0:k),v?w-k:w,v?h:h-k);
}
static int addBlank(Mosaic *m,int i,int vertical){
 if(i<0||i>=m->used||m->t[i].first>=0||m->used>=2*MaxPanes-1)return -1;
 int a=leaf(m,m->t[i].term);
 int b=leaf(m,-1);
 divideTile(m,i,vertical,a,b,.5);
 return b;
}
// Reconstruct the existing row bands or scenic asymmetric split on first edit.
static int seedTiles(Mosaic *m,int *ids,int count,int bands,int scenic,double sx,double sy){
 int i=leaf(m,ids[0]);
 if(count==1)return i;
 int v=scenic||bands==1;
 int k=scenic?2:v?1:count/bands;
 int a=seedTiles(m,ids,k,scenic?2:1,0,sx,sy);
 int b=seedTiles(m,ids+k,count-k,v?1:bands-1,0,sx,sy);
 double ratio=v?sx:sy;
 divideTile(m,i,v,a,b,ratio>0?ratio:1.0/(v?count:bands));
 return i;
}
static double soundValue(double base,double peak,double level,double last,double now,int *active){
 *active=last>0&&now-last<.25;
 return base+(peak-base)*(*active?level:0);
}

@class TileEditor, AppletTimelineState, AppletTimelineView, ParameterControl;

static NSString *communityRelease(void) {
 NSString *version=[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
 return [@"Community Version " stringByAppendingString:version.length?version:@"10.7"];
}

@interface MetallityAboutPanel : NSPanel
@end

@implementation MetallityAboutPanel
-(BOOL)worksWhenModal { return YES; }

-(void)addLine:(NSString *)text y:(CGFloat)y font:(NSFont *)font color:(NSColor *)color {
 NSTextField *line=[NSTextField labelWithString:text];
 line.font=font;
 line.textColor=color;
 line.alignment=NSTextAlignmentCenter;
 line.frame=NSMakeRect(12,y,416,ceil(line.fittingSize.height)+2);
 [self.contentView addSubview:line];
}

-(void)addLinks:(NSArray<NSArray<NSString *> *> *)links y:(CGFloat)y {
 NSMutableArray<NSButton *> *buttons=[NSMutableArray new];
 CGFloat width=0;
 for(NSArray<NSString *> *pair in links){
  NSButton *link=[NSButton buttonWithTitle:pair[0] target:self action:@selector(openLink:)];
  link.bordered=NO;
  link.toolTip=pair[1];
  link.attributedTitle=[[NSAttributedString alloc]initWithString:pair[0] attributes:@{
   NSFontAttributeName:[NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
   NSForegroundColorAttributeName:NSColor.linkColor,
   NSUnderlineStyleAttributeName:@(NSUnderlineStyleSingle)}];
  CGFloat w=ceil(link.attributedTitle.size.width)+12;
  link.frame=NSMakeRect(0,y,w,24);
  [buttons addObject:link];
  width+=w;
 }
 CGFloat gap=12;
 CGFloat x=floor((NSWidth(self.contentView.bounds)-width-gap*(buttons.count-1))/2);
 for(NSButton *button in buttons){
  [button setFrameOrigin:NSMakePoint(x,y)];
  [self.contentView addSubview:button];
  x+=NSWidth(button.frame)+gap;
 }
}

-(void)openLink:(NSButton *)button {
 NSURL *url=[NSURL URLWithString:button.toolTip];
 if(url)[NSWorkspace.sharedWorkspace openURL:url];
}

-(instancetype)init {
 self=[super initWithContentRect:NSMakeRect(0,0,440,388)
                       styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable
                         backing:NSBackingStoreBuffered defer:NO];
 if(!self)return nil;
 self.title=@"About Metallity";
 self.releasedWhenClosed=NO;
 self.floatingPanel=YES;
 self.collectionBehavior=NSWindowCollectionBehaviorFullScreenAuxiliary;
 NSImageView *icon=[[NSImageView alloc]initWithFrame:NSMakeRect(160,252,120,120)];
 icon.image=NSApp.applicationIconImage;
 icon.imageScaling=NSImageScaleProportionallyUpOrDown;
 [self.contentView addSubview:icon];
 [self addLine:@"METALLITY" y:211 font:[NSFont systemFontOfSize:31 weight:NSFontWeightHeavy] color:NSColor.labelColor];
 [self addLine:communityRelease() y:188 font:[NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightMedium] color:NSColor.secondaryLabelColor];
 [self addLine:@"Compose live terminal visuals and send them to OBS." y:150 font:[NSFont systemFontOfSize:13] color:NSColor.labelColor];
 [self addLine:@"BUILT WITH" y:111 font:[NSFont systemFontOfSize:11 weight:NSFontWeightSemibold] color:NSColor.secondaryLabelColor];
 [self addLinks:@[
  @[@"Objective-C",@"https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/Introduction/Introduction.html"],
  @[@"Syphon",@"https://syphon.github.io/"],
  @[@"Metal",@"https://developer.apple.com/metal/"]] y:83];
 NSBox *rule=[[NSBox alloc]initWithFrame:NSMakeRect(36,57,368,1)];
 rule.boxType=NSBoxSeparator;
 [self.contentView addSubview:rule];
 [self addLinks:@[
  @[@"GNU GPL v3",@"https://www.gnu.org/licenses/gpl-3.0.html"],
  @[@"Issues? Hit me",@"https://github.com/ANSIAbuseHotline/metallity/issues"]] y:21];
 [self center];
 return self;
}
@end

@interface Host:NSObject<NSApplicationDelegate,MTKViewDelegate,NSWindowDelegate> { NSWindow *window; MTKView *view; id<MTLDevice> gpu; id<MTLCommandQueue> queue; id<MTLRenderPipelineState> pipe; id<MTLTexture> atlas; NSMutableDictionary *glyphs; CTFontRef font; NSArray<Term*> *terms; NSString *settingsAppletID; int cols,rows,split,left,right; NSRect rects[MaxPanes]; NSMenu *appletsMenu; NSMenuItem *appletsMenuItem; NSDictionary *pendingConfiguration, *activeConfiguration; NSArray *pendingItems; AppletHelp *parameterHelp; NSMutableSet<NSString *> *closedAppletIDs; NSTimer *cycle,*art,*pump; BOOL scenic,randomize,jitter,carnivalMode,stress; double interval,variation,duration,started,lastLog; NSUInteger turn; id keyMonitor; int nextGlyph; NSArray *selected; double resolution; id mouseMonitor; NSInteger mousePane; NSString *stockHelper; dispatch_semaphore_t gpuSlots; BOOL returningToMenu, fullScreenTransition; NSInteger performance; BOOL smooth; BOOL editing, applyRequested, sessionScenic; NSTimer *settingsDrawTimer,*syphonFrameTimer;
 MetallityAboutPanel *aboutPanel;
 id<TermhostSyphonPublisher> syphonServer;
 id<MTLTexture> syphonTexture,publishedSyphonFrame;
 CGSize syphonFrameSize;
 NSInteger outputAspect,outputRate,outputScale,previewDivisor;
 BOOL positionKeys,saveOnlyPending;
 NSDictionary *exitBaseline;
 id<NSObject> syphonActivity;
 NSView *liveBar,*liveEditor,*paneBar;
 TileEditor *tileEditor;
 NSButton *editButton,*reactButton;
 NSTextField *paneHint;
 Mosaic mosaic;
 NSArray *tileOwners,*tileIndices;
 BOOL manualTiles;
 int pickedTile,dragTile,dragLine;
 int reactSocket,reactBand;
 __weak Term *reactTerm;
 NSDictionary *reactOption;
 NSString *lastToken;
 double reactBase,reactPeak,nextSound,lastSound,level;
 NSLayoutConstraint *editorLeft;
 NSPopUpButton *liveApplet,*liveParameter;
 ParameterControl *liveControl;
 __weak Term *liveTerm;
 AppletTimelineView *timelineView;
 __weak Term *timelineTerm;
 NSMapTable<Term *,AppletTimelineState *> *timelines;
}
-(void)paintTiles;
-(void)editTile:(NSEvent *)e;
-(NSString *)paneTitle:(NSUInteger)i;
-(void)chooseReaction;
-(void)endReaction;
-(void)launch:(NSUInteger)i;
-(void)setSessionCornersRounded:(BOOL)rounded;
-(void)layout;
-(void)shuffle;
-(void)scheduleCycle;
-(void)returnToMenu;
-(void)refreshAppletsMenu;
-(void)startPump;
-(BOOL)canDrawSyphonPreview;
-(void)rememberSyphonFrameSize;
-(void)publishSyphonFrame;
-(void)tick;
-(void)openTimeline:(NSMenuItem *)sender;
-(void)closeTimeline:(id)sender;
-(BOOL)timelineIsPlaying;
-(void)tickTimeline:(Term *)term now:(double)now;
-(BOOL)overlay:(NSUInteger)i;
-(id<MTLRenderPipelineState>)rendererPipeline;
@end
static BOOL showControlDeck=NO,stressMode=NO,syphonMode=NO;static double runDuration=0;
static NSString *configPath(void){return [NSHomeDirectory() stringByAppendingPathComponent:@".config/termhost/config.json"];}
static NSString *previousConfigPath(void){return [configPath() stringByAppendingString:@".previous"];}

static NSDictionary *configurationFromData(NSData *data) {
 if(!data)return nil;
 id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
 if(![decoded isKindOfClass:NSDictionary.class])return nil;
 NSArray *toys=decoded[@"toys"];
 if(![toys isKindOfClass:NSArray.class])return nil;
 for(id item in toys)
  if(![item isKindOfClass:NSDictionary.class]||![item[@"path"] isKindOfClass:NSString.class]||
     ![item[@"path"] length])return nil;
 return decoded;
}

static NSDictionary *loadSavedConfiguration(void) {
 NSDictionary *configuration=configurationFromData([NSData dataWithContentsOfFile:configPath()]);
 if(configuration)return configuration;
 configuration=configurationFromData([NSData dataWithContentsOfFile:previousConfigPath()]);
 if(configuration)NSLog(@"Restoring previous Metallity settings from %@",previousConfigPath());
 return configuration;
}

// Keep the previous valid file under the same hidden directory. Serialise saves across app instances.
static BOOL saveConfigIfCurrent(NSDictionary *configuration,NSDictionary *expected,NSError **error) {
 NSData *updated=[NSJSONSerialization dataWithJSONObject:configuration options:NSJSONWritingPrettyPrinted error:error];
 if(!updated)return NO;
 NSString *path=configPath(),*directory=path.stringByDeletingLastPathComponent;
 NSFileManager *files=NSFileManager.defaultManager;
 if(![files createDirectoryAtPath:directory withIntermediateDirectories:YES
                        attributes:@{NSFilePosixPermissions:@(0700)} error:error])return NO;
 NSString *lockPath=[directory stringByAppendingPathComponent:@".config.lock"];
 int lock=open(lockPath.fileSystemRepresentation,O_CREAT|O_RDWR|O_CLOEXEC,0600);
 if(lock<0){
  if(error)*error=[NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
  return NO;
 }
 int result;
 do {result=flock(lock,LOCK_EX);} while(result<0&&errno==EINTR);
 if(result<0){
  int code=errno;
  close(lock);
  if(error)*error=[NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
  return NO;
 }
 NSError *readError=nil;
 NSData *old=[NSData dataWithContentsOfFile:path options:0 error:&readError];
 NSDictionary *oldConfiguration=configurationFromData(old);
 BOOL saved;
 if(expected&&oldConfiguration&&![oldConfiguration isEqual:expected]){
  close(lock);
  return NO;
 }
 if(!old&&readError&&(![readError.domain isEqual:NSCocoaErrorDomain]||(readError.code!=NSFileReadNoSuchFileError&&readError.code!=NSFileNoSuchFileError))){
  if(error)*error=readError;
  saved=NO;
 }else if([oldConfiguration isEqual:configuration]){
  saved=YES;
 }else if(oldConfiguration&&![old writeToFile:previousConfigPath() options:NSDataWritingAtomic error:error]){
  saved=NO;
 }else{
  saved=[updated writeToFile:path options:NSDataWritingAtomic error:error];
 }
 close(lock);
 return saved;
}

static NSString *const AppletIDKey = @"id";
enum { DeckCloseApplet = 1004, DeckDuplicateApplet, DeckResetApplet, DeckReloadApplet };

static NSArray *identifiedCatalog(NSArray *catalog) {
 NSMutableArray *identified=[NSMutableArray new];
 NSMutableSet *ids=[NSMutableSet new];
 for(NSDictionary *item in catalog){
  NSMutableDictionary *entry=[item mutableCopy];
  NSString *identifier=entry[AppletIDKey];
  if(![identifier isKindOfClass:NSString.class]||!identifier.length||[ids containsObject:identifier]){
   identifier=NSUUID.UUID.UUIDString;
   entry[AppletIDKey]=identifier;
  }
  [ids addObject:identifier];
  [identified addObject:entry];
 }
 return identified;
}

static NSDictionary *profileCatalog(void) {
 static NSDictionary *catalog;
 static dispatch_once_t once;
 dispatch_once(&once,^{
  static const unsigned char bytes[]={
#include "AppletProfiles.inc"
  };
  NSData *data=[NSData dataWithBytes:bytes length:sizeof bytes];
  catalog=[NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
 });
 return catalog;
}

static NSDictionary *appletProfile(NSString *executable) {
 return executable.length?profileCatalog()[@"applets"][executable]:nil;
}

static NSDictionary *entryProfile(NSDictionary *entry) {
 return appletProfile([entry[@"path"] lastPathComponent]);
}

static NSArray *helpOptions(NSDictionary *item) {
 return item[@"_helpOptions"]?:@[];
}

static BOOL selfConfiguredRC2(NSDictionary *item) {
 BOOL motionPreset=NO,hypercaresse=NO;
 for(NSDictionary *option in helpOptions(item)){
  if([option[@"name"] isEqual:@"scenic"]&&[option[@"control"] isEqual:@"DROPDOWN"])motionPreset=YES;
  if([option[@"name"] isEqual:@"hypercaresse"]&&[option[@"control"] isEqual:@"CHECKBOX"])hypercaresse=YES;
 }
 return motionPreset&&hypercaresse;
}

static BOOL legacyRC2(NSDictionary *item) {
 return [[item[@"path"] lastPathComponent] isEqual:@"rc2"]&&!selfConfiguredRC2(item);
}

static void migrateRCParameters(NSMutableDictionary *item) {
 if(!selfConfiguredRC2(item))return;
 NSMutableDictionary *values=[item[@"parameters"] mutableCopy]?:[NSMutableDictionary new];
 NSDictionary *motion=item[@"rcMotion"];
 if([motion isKindOfClass:NSDictionary.class]){
  for(NSString *key in motion)
   if(!values[key]&&[motion[key] isKindOfClass:NSNumber.class])values[key]=motion[key];
 }
 if(item[@"rcPreset"]&&!values[@"scenic"])
  values[@"scenic"]=[item[@"rcPreset"] integerValue]==2?@"2":@"1";
 if(item[@"rcBounce"]&&!values[@"no-bounce"])values[@"no-bounce"]=@(![item[@"rcBounce"] boolValue]);
 if(item[@"rcRandom"]&&!values[@"variation"])
  values[@"variation"]=[item[@"rcRandom"] boolValue]?(item[@"rcVariation"]?:@15):@0;
 if(item[@"grab"]&&!values[@"grab"])values[@"grab"]=@([item[@"grab"] boolValue]);
 if(item[@"caress"]&&!values[@"hypercaresse"])values[@"hypercaresse"]=@([item[@"caress"] boolValue]);
 if(item[@"caressInterval"]&&!values[@"caress-interval"])values[@"caress-interval"]=item[@"caressInterval"];
 if(values.count)item[@"parameters"]=values;
 [item removeObjectsForKeys:@[@"rcPreset",@"rcMotion",@"rcBounce",@"rcRandom",@"rcVariation",
                              @"grab",@"caress",@"caressInterval"]];
}

static NSString *longFlag(NSString *name) {
 return [@"--" stringByAppendingString:name];
}

static double clampOption(NSDictionary *option,double value) {
 double min=[option[@"minimum"] doubleValue],max=[option[@"maximum"] doubleValue];
 return isfinite(value)?MAX(min,MIN(max,value)):[option[@"default"] doubleValue];
}

static const CGFloat AppletSliderWidth=280;

static double steppedSliderValue(double value,double min,double max,double step,double fallback) {
 double limited=isfinite(value)?MAX(min,MIN(max,value)):fallback;
 double inSteps=limited/step;
 return isfinite(inSteps)?MAX(min,MIN(max,round(inSteps)*step)):limited;
}

static double appletSliderValue(NSDictionary *option,double value) {
 NSString *unit=[option[@"unit"] lowercaseString];
 double span=[option[@"maximum"] doubleValue]-[option[@"minimum"] doubleValue];
 double step=([unit isEqual:@"degrees"]||[unit isEqual:@"integer"]||
              ([unit isEqual:@"seconds"]&&span>1.0))?1.0:0.01;
 return steppedSliderValue(value,[option[@"minimum"] doubleValue],[option[@"maximum"] doubleValue],
                           step,[option[@"default"] doubleValue]);
}

static NSString *compactSliderNumber(double value,BOOL wholeNumbers) {
 if(wholeNumbers)return [NSString stringWithFormat:@"%.0f",value];
 if(fabs(value)<0.005)value=0;
 NSString *text=[NSString stringWithFormat:@"%.2f",value];
 while([text hasSuffix:@"0"])text=[text substringToIndex:text.length-1];
 if([text hasSuffix:@"."])text=[text substringToIndex:text.length-1];
 return text;
}

static NSString *appletSliderString(NSDictionary *option,double value) {
 value=appletSliderValue(option,value);
 NSString *unit=[option[@"unit"] lowercaseString];
 double span=[option[@"maximum"] doubleValue]-[option[@"minimum"] doubleValue];
 BOOL whole=[unit isEqual:@"degrees"]||[unit isEqual:@"integer"]||
            ([unit isEqual:@"seconds"]&&span>1.0);
 return compactSliderNumber(value,whole);
}

static id savedParameter(NSDictionary *item,NSDictionary *option) {
 NSString *name=option[@"name"];
 id value=item[@"parameters"][name];
 if(value){
  if(!option[@"range"]&&[value isKindOfClass:NSDictionary.class])return value[@"fixed"];
  return value;
 }
 NSDictionary *profile=entryProfile(item);
 NSString *key=profile[@"legacyParameters"][name];
 if(!key)return nil;
 NSDictionary *rangeKeys=profile[@"legacyRange"];
 if(option[@"range"]&&rangeKeys&&[item[rangeKeys[@"enabled"]] boolValue]){
  NSMutableDictionary *range=[@{@"random":@YES} mutableCopy];
  range[@"fixed"]=item[key];
  range[@"lower"]=item[rangeKeys[@"lower"]];
  range[@"upper"]=item[rangeKeys[@"upper"]];
  return range;
 }
 return item[key];
}

static NSDictionary *parameterRange(NSDictionary *option,id saved) {
 NSDictionary *values=[saved isKindOfClass:NSDictionary.class]?saved:@{};
 NSArray *bounds=option[@"range"];
 id fixedValue=[saved respondsToSelector:@selector(doubleValue)]?saved:values[@"fixed"];
 double fixed=clampOption(option,[(fixedValue?:option[@"default"]) doubleValue]);
 double lower=clampOption(bounds[0],[(values[@"lower"]?:bounds[0][@"default"]) doubleValue]);
 double upper=clampOption(bounds[1],[(values[@"upper"]?:@(fixed)) doubleValue]);
 if(lower>upper){
  upper=clampOption(bounds[1],lower);
  lower=clampOption(bounds[0],upper);
 }
 return @{@"random":@([values[@"random"] boolValue]),@"fixed":@(fixed),@"lower":@(lower),@"upper":@(upper)};
}

static NSArray<NSString *> *helpArguments(NSDictionary *item) {
 NSMutableArray *argv=[NSMutableArray new];
 for(NSDictionary *option in helpOptions(item)){
  id saved=savedParameter(item,option);
  if(!saved)continue;
  NSString *flag=longFlag(option[@"name"]),*control=option[@"control"];
  if([control isEqual:@"CHECKBOX"]){
   if([saved respondsToSelector:@selector(boolValue)]&&[saved boolValue])[argv addObject:flag];
  }else if([control isEqual:@"ANSISELECT"]||[control isEqual:@"DROPDOWN"]){
   if([option[@"choices"] containsObject:saved])[argv addObjectsFromArray:@[flag,saved]];
  }else if([control isEqual:@"FILES"]&&[saved isKindOfClass:NSArray.class]){
   for(id path in saved)
    if([path isKindOfClass:NSString.class]&&[path length])[argv addObjectsFromArray:@[flag,path]];
  }else if([control isEqual:@"SLIDER"]){
   if(option[@"range"]){
    NSDictionary *values=parameterRange(option,saved);
    NSArray *bounds=option[@"range"];
    if([values[@"random"] boolValue])
     [argv addObjectsFromArray:@[longFlag(bounds[0][@"name"]),[values[@"lower"] stringValue],
                                 longFlag(bounds[1][@"name"]),[values[@"upper"] stringValue]]];
    else [argv addObjectsFromArray:@[flag,[values[@"fixed"] stringValue]]];
   }else if([saved respondsToSelector:@selector(doubleValue)])
    [argv addObjectsFromArray:@[flag,[@(clampOption(option,[saved doubleValue])) stringValue]]];
  }
 }
 return argv;
}

static NSArray *oldDefaults(void) {
 NSMutableArray *entries=[NSMutableArray new];
 for(NSString *name in profileCatalog()[@"defaultApplets"]){
  NSString *path=[NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:name];
  [entries addObject:@{@"path":path,@"enabled":@YES,@"args":@"[]"}];
 }
 return entries;
}

static NSButton *check(NSString *title,BOOL on){NSButton *b=[NSButton checkboxWithTitle:title target:nil action:nil];b.state=on?NSControlStateValueOn:NSControlStateValueOff;return b;}
static NSTextField *field(NSString *v){NSTextField *f=[[NSTextField alloc]initWithFrame:NSMakeRect(0,0,470,24)];f.stringValue=v;return f;}

static NSArray *parseFlags(NSString *text){
 NSMutableArray *out=[NSMutableArray new];NSMutableString *word=[NSMutableString new];unichar quote=0;BOOL escaped=NO,active=NO;
 for(NSUInteger i=0;i<text.length;i++){unichar c=[text characterAtIndex:i];if(escaped){[word appendFormat:@"%C",c];escaped=NO;active=YES;continue;}if(c=='\\'&&quote!='\''){escaped=YES;active=YES;continue;}if(quote){if(c==quote)quote=0;else [word appendFormat:@"%C",c];continue;}if(c=='\''||c=='"'){quote=c;active=YES;continue;}if([NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:c]){if(active){[out addObject:[word copy]];[word setString:@""];active=NO;}continue;}[word appendFormat:@"%C",c];active=YES;}
 if(quote||escaped)return nil;if(active)[out addObject:[word copy]];return out;
}
static NSString *flagText(NSDictionary *item){if(item[@"flags"])return item[@"flags"];id old=[NSJSONSerialization JSONObjectWithData:[(item[@"args"]?:@"[]") dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];NSMutableArray *parts=[NSMutableArray new];if([old isKindOfClass:NSArray.class])for(id v in old)if([v isKindOfClass:NSString.class])[parts addObject:[NSString stringWithFormat:@"'%@'",[v stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]]];return [parts componentsJoinedByString:@" "];}
static BOOL usesFlags(NSDictionary *item) {
 return item[@"flagsEnabled"] ? [item[@"flagsEnabled"] boolValue] : flagText(item).length>0;
}

static NSArray<NSString *> *configuredFlags(NSDictionary *item) {
 return usesFlags(item) ? parseFlags(flagText(item)) : @[];
}

static BOOL isExecutable(NSString *path) {
 BOOL directory=NO;
 return path.length && [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] &&
        !directory && access(path.fileSystemRepresentation,X_OK)==0;
}

static NSString *resolveBinary(NSString *input){
 NSString *n=[input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(!n.length)return nil;
 NSMutableArray *paths=[NSMutableArray new];if(input.isAbsolutePath&&isExecutable(input))return input.stringByStandardizingPath;if([n containsString:@"/"]){NSString *p=n.stringByExpandingTildeInPath;if(!p.isAbsolutePath)p=[NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:p];[paths addObject:p];}else{NSString *env=NSProcessInfo.processInfo.environment[@"PATH"]?:@"";for(NSString *d in [[env stringByAppendingString:@":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"] componentsSeparatedByString:@":"]){[paths addObject:[(d.length?d:NSFileManager.defaultManager.currentDirectoryPath) stringByAppendingPathComponent:n]];}}
 for(NSString *p in paths){NSString *q=p.stringByStandardizingPath;if(isExecutable(q))return q;}return nil;
}
static NSArray *migrateRC(NSArray *catalog){NSMutableArray *out=[NSMutableArray new];for(NSDictionary *item in catalog){NSMutableDictionary *d=[item mutableCopy];if([[d[@"path"] lastPathComponent] isEqual:@"rc2"]&&!d[@"rcMotion"]&&!d[@"parameters"]){NSArray *args=parseFlags(flagText(d));if(args){NSMutableArray *rest=[NSMutableArray new];NSMutableDictionary *motion=[NSMutableDictionary new];NSArray *keys=@[@"yaw-amplitude",@"yaw-period",@"yaw-damping",@"z-depth",@"z-period",@"z-damping",@"tumble-speed"];for(NSUInteger i=0;i<args.count;i++){NSString *a=args[i];if([a isEqual:@"--grab"]){d[@"grab"]=@YES;continue;}if([a isEqual:@"--no-bounce"]){d[@"rcBounce"]=@NO;continue;}if([a isEqual:@"--scenic"]){d[@"rcPreset"]=@1;if(i+1<args.count&&[@[@"1",@"2"] containsObject:args[i+1]])d[@"rcPreset"]=@([args[++i] integerValue]);continue;}if([a hasPrefix:@"--"]&&[keys containsObject:[a substringFromIndex:2]]&&i+1<args.count){motion[[a substringFromIndex:2]]=@([args[++i] doubleValue]);continue;}[rest addObject:[NSString stringWithFormat:@"'%@'",[a stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]]];}if(rest.count!=args.count){d[@"rcMotion"]=motion;d[@"flags"]=[rest componentsJoinedByString:@" "];}}}[out addObject:d];}return out;}
static NSInteger defaultScale(NSDictionary *d){if(d[@"scale"])return MAX(0,MIN(4,[d[@"scale"] integerValue]));NSString *n=[d[@"path"] lastPathComponent];return [@[@"pixelwake",@"pixelglyph"] containsObject:n]?1:0;}
static BOOL hasRC2(NSArray *items){for(NSDictionary *d in items)if([d[@"enabled"] boolValue]&&[[d[@"path"] lastPathComponent] isEqual:@"rc2"])return YES;return NO;}
static NSArray *migrateProfiles(NSArray *input) {
 NSArray *catalog=input;
 for(NSDictionary *rule in profileCatalog()[@"migrations"]){
  NSMutableArray *result=[NSMutableArray new];
  NSString *source=rule[@"fromExecutable"],*destination=rule[@"toExecutable"];
  NSString *enabledKey=rule[@"enabledSetting"];
  for(NSDictionary *item in catalog){
   NSString *name=[item[@"path"] lastPathComponent];
   if(![name isEqual:source]||!item[enabledKey]){
    [result addObject:item];
    continue;
   }
   NSMutableDictionary *original=[item mutableCopy];
   [original removeObjectsForKeys:rule[@"removeFromOriginal"]];
   if([item[enabledKey] boolValue]&&(!item[@"role"]||[item[@"role"] isEqual:rule[@"fromRole"]])){
    NSMutableDictionary *newEntry=[item mutableCopy];
    NSString *folder=[item[@"path"] stringByDeletingLastPathComponent];
    NSString *path=[folder stringByAppendingPathComponent:destination];
    if(!isExecutable(path)){
     for(NSDictionary *candidate in catalog){
      NSString *configured=candidate[@"path"];
      if([configured.lastPathComponent isEqual:destination]&&isExecutable(configured)){
       path=configured;
       break;
      }
     }
    }
    newEntry[@"path"]=path;
    NSString *runtimeKey=rule[@"runtimeSetting"];
    if(runtimeKey)newEntry[runtimeKey]=@YES;
    [newEntry removeObjectsForKeys:rule[@"removeFromNew"]];
    [result addObject:newEntry];
    original[@"enabled"]=@NO;
   }
   [result addObject:original];
  }
  catalog=result;
 }
 return catalog;
}

static BOOL legacyLocalApplet(NSDictionary *item) {
 return [[item[@"path"] lastPathComponent] isEqual:@"pixelwake"]&&
        (item[@"role"]||item[@"image"]||item[@"folder"]);
}

static NSString *legacyArtworkFolder(void) {
 NSString *folder=[NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"art"];
 NSArray *entries=[NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil];
 NSArray *extensions=@[@"png",@"jpg",@"jpeg",@"bmp"];
 for(NSString *name in entries)
  if(![name hasPrefix:@"."]&&[extensions containsObject:name.pathExtension.lowercaseString])return folder;
 return nil;
}

static NSArray *mergeLocalAppletEntries(NSArray *catalog) {
 NSMutableArray *result=[NSMutableArray new];
 NSMutableSet *merged=[NSMutableSet new];
 for(NSDictionary *entry in catalog){
  if(!legacyLocalApplet(entry)){[result addObject:entry];continue;}
  NSString *binary=[entry[@"path"] stringByStandardizingPath];
  if([merged containsObject:binary])continue;
  [merged addObject:binary];

  NSMutableArray *group=[NSMutableArray new];
  NSDictionary *preferred=nil;
  for(NSDictionary *candidate in catalog){
   if(!legacyLocalApplet(candidate)||![[candidate[@"path"] stringByStandardizingPath] isEqual:binary])continue;
   [group addObject:candidate];
   if([candidate[@"enabled"] boolValue]&&(!preferred||[preferred[@"role"] isEqual:@"logos"]))
    preferred=candidate;
  }
  NSMutableDictionary *item=[(preferred?:entry) mutableCopy];
  NSMutableDictionary *parameters=[item[@"parameters"] mutableCopy]?:[NSMutableDictionary new];
  NSMutableOrderedSet *images=[NSMutableOrderedSet new];
  if([parameters[@"image"] isKindOfClass:NSArray.class])[images addObjectsFromArray:parameters[@"image"]];
  for(NSDictionary *candidate in group){
   if(preferred&&![candidate[@"enabled"] boolValue])continue;
   BOOL logos=[candidate[@"role"] isEqual:@"logos"];
   NSString *path=candidate[logos?@"folder":@"image"];
   if(!path.length&&!logos&&[candidate[@"enabled"] boolValue])path=legacyArtworkFolder();
   if(path.length)[images addObject:path];
  }
  if(images.count){parameters[@"image"]=images.array;item[@"parameters"]=parameters;}
  [item removeObjectsForKeys:@[@"role",@"image",@"folder"]];
  [result addObject:item];
 }
 return result;
}

static NSString *flagError(NSDictionary *item) {
 NSArray *args=configuredFlags(item);
 if(!args)return @"Unclosed quote or trailing escape.";
 NSDictionary *profile=entryProfile(item);
 NSMutableSet *reserved=[NSMutableSet setWithArray:profile[@"reservedFlags"]?:@[]];
 NSArray *generated=helpArguments(item);
 NSMutableArray *groups=[NSMutableArray new];
 for(NSDictionary *option in helpOptions(item)){
  NSString *flag=longFlag(option[@"name"]);
  NSArray *bounds=option[@"range"];
  if(bounds.count==2)[groups addObject:@[flag,longFlag(bounds[0][@"name"]),longFlag(bounds[1][@"name"])]];
  BOOL hasValue=[generated containsObject:flag];
  for(NSDictionary *bound in bounds)
   if([generated containsObject:longFlag(bound[@"name"])])hasValue=YES;
  if(hasValue){
   [reserved addObject:flag];
   for(NSDictionary *bound in bounds)[reserved addObject:longFlag(bound[@"name"])];
  }
 }
 if(legacyRC2(item))[reserved addObjectsFromArray:@[@"--grab",@"--scenic",@"--yaw-amplitude",@"--yaw-period",@"--yaw-damping",@"--z-depth",@"--z-period",@"--z-damping",@"--tumble-speed",@"--no-bounce"]];
 NSMutableSet *usedFlags=[NSMutableSet new];
 for(NSString *arg in args){
  if(strlen(arg.UTF8String)!=[arg lengthOfBytesUsingEncoding:NSUTF8StringEncoding])return @"Arguments cannot contain null characters.";
  NSString *key=[[arg componentsSeparatedByString:@"="] firstObject];
  [usedFlags addObject:key];
  if([reserved containsObject:key])return [NSString stringWithFormat:@"%@ is controlled by the GUI.",key];
 }
 for(NSArray *group in groups)
  if([usedFlags containsObject:group[0]]&&([usedFlags containsObject:group[1]]||[usedFlags containsObject:group[2]]))
   return @"Fixed value conflicts with its range.";
 return nil;
}

static NSString *configurationError(NSDictionary *item) {
 NSString *error=flagError(item);
 if(error)return error;
 if(!isExecutable(item[@"path"]))return @"Choose an executable file.";
 NSFileManager *files=NSFileManager.defaultManager;
 for(NSDictionary *option in helpOptions(item)){
  if(![option[@"control"] isEqual:@"FILES"])continue;
  id paths=savedParameter(item,option);
  if(![paths isKindOfClass:NSArray.class])continue;
  for(NSString *path in paths){
   BOOL directory=NO;
   if(![path isKindOfClass:NSString.class]||![files fileExistsAtPath:path isDirectory:&directory]||
      ![files isReadableFileAtPath:path]||(directory&&![option[@"directories"] boolValue]))
    return [NSString stringWithFormat:@"Choose a readable path for %@.",option[@"label"]];
  }
 }
 return nil;
}

static NSColor *deckColor(unsigned rgb){return [NSColor colorWithSRGBRed:((rgb>>16)&255)/255.0 green:((rgb>>8)&255)/255.0 blue:(rgb&255)/255.0 alpha:1];}
static NSImage *paletteIcon(NSUInteger i){
 static const unsigned colors[7][6]={{0xff0000,0xffff00,0x00ff00,0x00ffff,0x0000ff,0xff00ff},{0x073b13,0x12652a,0x26a443,0x50e870,0xb6ffbc,0xffffff},{0x592500,0x9c4900,0xe88b00,0xffbd38,0xffe5a0,0xffffff},{0x5935a8,0xfa66c4,0xffb4dc,0x66e8e5,0x626bff,0xffffff},{0x102b50,0x176ba0,0x38bde8,0x9eeaff,0xffffff,0x6699ff},{0x222222,0x555555,0x888888,0xaaaaaa,0xdddddd,0xffffff},{0xff4499,0x33bbff,0x99ff33,0xffcc00,0x9944ff,0xffffff}};
 NSImage *im=[[NSImage alloc]initWithSize:NSMakeSize(72,16)];[im lockFocus];for(int k=0;k<6;k++){[deckColor(colors[i][k]) setFill];NSRectFill(NSMakeRect(k*12,0,12,16));}[im unlockFocus];return im;
}
@interface AppletTabStrip : NSScrollView
@end

@implementation AppletTabStrip
-(void)scrollWheel:(NSEvent *)event {
 CGFloat delta=event.scrollingDeltaX;
 if(delta==0)delta=event.scrollingDeltaY;
 if(delta==0)return;
 NSClipView *clip=self.contentView;
 NSPoint origin=clip.bounds.origin;
 CGFloat distance=event.hasPreciseScrollingDeltas?delta:delta*12;
 CGFloat right=MAX(0,NSWidth(self.documentView.frame)-NSWidth(clip.bounds));
 origin.x=MAX(0,MIN(right,origin.x-distance));
 [clip scrollToPoint:origin];
 [self reflectScrolledClipView:clip];
}
@end

@interface DeckPreview:NSView
@property(nonatomic) BOOL scenic;
@end
@implementation DeckPreview
-(void)drawRect:(NSRect)dirty{(void)dirty;NSRect b=NSInsetRect(self.bounds,5,5);[[NSColor colorWithWhite:.09 alpha:1] setFill];[[NSBezierPath bezierPathWithRoundedRect:b xRadius:9 yRadius:9] fill];b=NSInsetRect(b,10,10);CGFloat w=b.size.width,h=b.size.height;NSRect tiles[]={NSMakeRect(b.origin.x,b.origin.y,w*.49,h),NSMakeRect(b.origin.x+w*.51,b.origin.y+h*.52,w*.49,h*.48),NSMakeRect(b.origin.x+w*.51,b.origin.y,w*.49,h*.48)};NSArray *names=@[@"GLYPH",@"WAKE",@"SEARCH"];for(int i=0;i<3;i++){[deckColor(i==0?0x164c43:i==1?0x34335f:0x25445d) setFill];[[NSBezierPath bezierPathWithRoundedRect:tiles[i] xRadius:4 yRadius:4] fill];[names[i] drawAtPoint:NSMakePoint(tiles[i].origin.x+8,NSMidY(tiles[i])-6) withAttributes:@{NSFontAttributeName:[NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightMedium],NSForegroundColorAttributeName:NSColor.whiteColor}];}if(self.scenic){NSBezierPath *p=[NSBezierPath bezierPath];[p moveToPoint:NSMakePoint(NSMidX(b),NSMaxY(b)-5)];[p lineToPoint:NSMakePoint(NSMinX(b)+w*.23,NSMinY(b)+5)];[p lineToPoint:NSMakePoint(NSMaxX(b)-w*.23,NSMinY(b)+5)];[p closePath];[[NSColor colorWithSRGBRed:.6 green:.95 blue:1 alpha:.85] setStroke];p.lineWidth=2;[p stroke];}}
@end
@interface DeckActions:NSObject
-(void)launch:(id)sender;-(void)browse:(id)sender;-(void)quit:(id)sender;-(void)layout:(id)sender;
@property(nonatomic,strong) DeckPreview *preview;
@property(nonatomic,strong) NSButton *overlayControl,*positionControl;
@property(nonatomic,strong) NSArray<NSView*> *variationViews;
@property(nonatomic,strong) NSBox *resizePane;
@property(nonatomic,weak) NSStackView *resizeStack;
@property(nonatomic,strong) NSLayoutConstraint *resizeHeight;
-(void)toggleVariation:(NSButton*)sender;
-(void)toggleCarnival:(NSButton*)sender;
@property(nonatomic,strong) NSArray *rc2Controls;
-(void)refreshOverlay:(id)sender;
@property(nonatomic,strong) NSTabView *tabs;
@property(nonatomic,strong) NSMutableArray<NSButton*> *tabButtons;
@property(nonatomic) NSInteger appletIndex;
@property(nonatomic,weak) NSTextField *binaryField;
@property(nonatomic,weak) NSOpenPanel *binaryPanel;
-(void)selectToy:(NSButton*)sender;
-(void)removeToy:(id)sender;
-(void)duplicateToy:(NSMenuItem *)sender;
-(void)resetToy:(NSMenuItem *)sender;
-(void)chooseRecent:(NSPopUpButton *)sender;
@end
static void resizeDeckDocument(NSStackView *stack);

@implementation DeckActions
-(void)toggleVariation:(NSButton*)sender {
 for(NSView *v in self.variationViews)v.hidden=sender.state!=NSControlStateValueOn;
 self.resizeHeight.constant=[(NSView *)self.resizePane.contentView fittingSize].height+48;
 if(self.resizeStack)resizeDeckDocument(self.resizeStack);
}
-(void)toggleCarnival:(NSButton*)sender {
 self.resizePane.hidden=sender.state!=NSControlStateValueOn;
 if(self.resizeStack)resizeDeckDocument(self.resizeStack);
}
-(void)refreshOverlay:(id)sender{BOOL available=NO;for(NSButton *b in self.rc2Controls)if(b.state==NSControlStateValueOn)available=YES;self.overlayControl.enabled=available;if(!available)self.overlayControl.state=NSControlStateValueOff;[self layout:self.overlayControl];}
-(void)selectToy:(NSButton*)sender{[self.tabs selectTabViewItemAtIndex:sender.tag];for(NSButton *b in self.tabButtons)b.state=(b==sender?NSControlStateValueOn:NSControlStateValueOff);}
-(void)appletAction:(NSInteger)code index:(NSInteger)index {
 [NSApp.modalWindow makeFirstResponder:nil];
 self.appletIndex=index;
 [NSApp stopModalWithCode:code];
}
-(void)removeToy:(id)sender{[self appletAction:DeckCloseApplet index:[sender tag]];}
-(void)duplicateToy:(NSMenuItem *)sender{[self appletAction:DeckDuplicateApplet index:sender.tag];}
-(void)resetToy:(NSMenuItem *)sender{[self appletAction:DeckResetApplet index:sender.tag];}
-(void)chooseRecent:(NSPopUpButton *)sender {
 NSString *path=sender.selectedItem.representedObject;
 if(!path)return;
 if(self.binaryPanel){
  self.binaryPanel.directoryURL=[NSURL fileURLWithPath:path.stringByDeletingLastPathComponent isDirectory:YES];
 }else{
  self.binaryField.stringValue=path;
 }
}
-(void)launch:(id)sender{[NSApp.modalWindow makeFirstResponder:nil];[NSApp stopModalWithCode:NSAlertFirstButtonReturn];}
-(void)browse:(id)sender{[NSApp.modalWindow makeFirstResponder:nil];[NSApp stopModalWithCode:NSAlertSecondButtonReturn];}
-(void)quit:(id)sender{[NSApp stopModalWithCode:NSAlertThirdButtonReturn];}
-(void)layout:(NSButton*)sender{self.preview.scenic=sender.state==NSControlStateValueOn;self.positionControl.enabled=self.preview.scenic;[self.preview setNeedsDisplay:YES];}
@end

static NSPopUpButton *recentPicker(NSArray<NSString *> *recent,NSRect frame,DeckActions *actions) {
 NSPopUpButton *history=[[NSPopUpButton alloc]initWithFrame:frame pullsDown:NO];
 [history addItemWithTitle:@"Recently added"];
 history.lastItem.enabled=NO;
 history.menu.autoenablesItems=NO;
 for(NSString *path in recent){
  [history addItemWithTitle:path];
  history.lastItem.representedObject=path;
  history.lastItem.enabled=isExecutable(path);
 }
 history.target=actions;
 history.action=@selector(chooseRecent:);
 return history;
}

static NSStackView *deckStack(void){NSStackView *v=[NSStackView stackViewWithViews:@[]];v.orientation=NSUserInterfaceLayoutOrientationVertical;v.alignment=NSLayoutAttributeLeading;v.spacing=10;return v;}
static void resizeDeckDocument(NSStackView *stack) {
 NSView *document=stack.superview;
 NSClipView *clip=(NSClipView *)document.superview;
 if(![clip isKindOfClass:NSClipView.class])return;
 CGFloat offset=NSMaxY(document.bounds)-NSMaxY(clip.bounds);
 CGFloat height=stack.fittingSize.height;
 CGFloat documentHeight=MAX(NSHeight(clip.bounds),height+40);
 [document setFrameSize:NSMakeSize(NSWidth(document.frame),documentHeight)];
 stack.frame=NSMakeRect(20,documentHeight-height-20,640,height);
 [clip scrollToPoint:NSMakePoint(clip.bounds.origin.x,
                                MAX(0,documentHeight-NSHeight(clip.bounds)-offset))];
 [(NSScrollView *)clip.superview reflectScrolledClipView:clip];
}

static void deckTab(NSTabView *tabs,NSString *name,NSStackView *stack) {
 NSTabViewItem *item=[[NSTabViewItem alloc]initWithIdentifier:name];
 item.label=name;
 NSScrollView *scroll=[[NSScrollView alloc]initWithFrame:NSMakeRect(0,0,700,430)];
 scroll.hasVerticalScroller=YES;
 scroll.hasHorizontalScroller=YES;
 scroll.autohidesScrollers=NO;
 scroll.horizontalScrollElasticity=NSScrollElasticityAllowed;
 scroll.verticalScrollElasticity=NSScrollElasticityAllowed;
 scroll.drawsBackground=NO;
 CGFloat height=stack.fittingSize.height;
 NSView *document=[[NSView alloc]initWithFrame:NSMakeRect(0,0,700,MAX(430,height+40))];
 stack.frame=NSMakeRect(20,NSHeight(document.bounds)-height-20,640,height);
 [document addSubview:stack];
 scroll.documentView=document;
 [scroll.contentView scrollToPoint:NSMakePoint(0,MAX(0,NSHeight(document.bounds)-NSHeight(scroll.contentView.bounds)))];
 item.view=scroll;
 [tabs addTabViewItem:item];
}
static NSPopUpButton *parameterChoiceMenu(NSDictionary *option,NSString *value) {
 NSPopUpButton *menu=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,0,250,26) pullsDown:NO];
 NSArray<NSString *> *choices=option[@"choices"],*labels=option[@"choice-labels"]?:choices;
 NSArray *swatches=@[@"classic",@"phosphor",@"amber",@"vaporwave",@"ice",@"mono",@"random"];
 BOOL palette=[option[@"control"] isEqual:@"ANSISELECT"];
 for(NSUInteger i=0;i<choices.count;i++){
  NSString *choice=choices[i];
  [menu addItemWithTitle:labels[i]];
  menu.lastItem.representedObject=choice;
  if(palette){
   NSUInteger index=[swatches indexOfObject:choice];
   if(index!=NSNotFound)menu.lastItem.image=paletteIcon(index);
  }
 }
 NSUInteger selected=[choices indexOfObject:value?:@""];
 [menu selectItemAtIndex:selected==NSNotFound?0:selected];
 return menu;
}

@interface ParameterSlider : NSObject
@property(nonatomic,strong) NSDictionary *option;
@property(nonatomic,strong) NSSlider *slider;
@property(nonatomic,strong) NSTextField *field;
@property(nonatomic) double value;
@property(nonatomic) BOOL logarithmic,offsetLogarithmic;
@property(nonatomic,copy) void (^change)(void);
-(instancetype)initWithOption:(NSDictionary *)option value:(double)value;
-(NSView *)row;
-(double)commit;
@end

@implementation ParameterSlider
-(instancetype)initWithOption:(NSDictionary *)option value:(double)value {
 if((self=[super init])){
  _option=option;
  double min=[option[@"minimum"] doubleValue],max=[option[@"maximum"] doubleValue];
  NSString *unit=[option[@"unit"] lowercaseString];
  _offsetLogarithmic=[unit isEqual:@"seconds"]&&max-min>=100;
  _logarithmic=!_offsetLogarithmic&&min>0&&max/min>100;
  _slider=[NSSlider sliderWithValue:0 minValue:_offsetLogarithmic?0:(_logarithmic?log(min):min)
                           maxValue:_offsetLogarithmic?log1p(max-min):(_logarithmic?log(max):max)
                             target:self action:@selector(update:)];
  [_slider.widthAnchor constraintEqualToConstant:AppletSliderWidth].active=YES;
  _slider.hidden=[unit isEqual:@"integer"]&&max-min>=1000000;
  _slider.continuous=YES;
  _slider.enabled=min<max;
  _field=field(@"");
  _field.target=self;
  _field.action=@selector(update:);
  [_field.widthAnchor constraintEqualToConstant:(_slider.hidden?112:72)].active=YES;
  self.value=value;
 }
 return self;
}

-(void)setValue:(double)value {
 _value=appletSliderValue(self.option,value);
 double min=[self.option[@"minimum"] doubleValue];
 self.slider.doubleValue=self.offsetLogarithmic?log1p(_value-min):(self.logarithmic?log(_value):_value);
 self.field.stringValue=appletSliderString(self.option,_value);
}

-(double)commit {
 NSScanner *scanner=[NSScanner scannerWithString:self.field.stringValue];
 scanner.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
 double number;
 if([scanner scanDouble:&number]&&scanner.isAtEnd&&isfinite(number))self.value=number;
 else self.value=_value;
 return _value;
}

-(void)update:(id)sender {
 if(sender==self.slider){
  double position=self.slider.doubleValue;
  double min=[self.option[@"minimum"] doubleValue];
  self.value=self.offsetLogarithmic?min+expm1(position):(self.logarithmic?exp(position):position);
 }else [self commit];
 if(self.change)self.change();
}

-(NSView *)row {
 NSString *label=self.option[@"label"],*unit=self.option[@"unit"];
 if(unit.length)label=[NSString stringWithFormat:@"%@ (%@)",label,unit];
 NSStackView *stack=deckStack();
 stack.spacing=3;
 [stack addArrangedSubview:[NSTextField labelWithString:label]];
 NSStackView *row=[NSStackView stackViewWithViews:self.slider.hidden?@[self.field]:@[self.slider,self.field]];
 row.orientation=NSUserInterfaceLayoutOrientationHorizontal;
 row.alignment=NSLayoutAttributeCenterY;
 [stack addArrangedSubview:row];
 return stack;
}
@end

@interface ParameterControl : NSObject
@property(nonatomic,strong) NSDictionary *option;
@property(nonatomic,strong) ParameterSlider *fixed,*lower,*upper;
@property(nonatomic,strong) NSButton *random,*checkbox;
@property(nonatomic,strong) NSView *fixedView,*rangeView;
@property(nonatomic,strong) NSPopUpButton *choiceMenu,*fileMenu;
@property(nonatomic,strong) NSButton *removeFile;
@property(nonatomic,strong) NSMutableArray<NSString *> *files;
@property(nonatomic,strong) id initial;
@property(nonatomic,weak) NSStackView *tabStack;
-(instancetype)initWithOption:(NSDictionary *)option item:(NSDictionary *)item;
-(NSView *)view;
-(id)readValue;
@end

@implementation ParameterControl
-(instancetype)initWithOption:(NSDictionary *)option item:(NSDictionary *)item {
 if((self=[super init])){
  self.option=option;
  id saved=savedParameter(item,option);
  NSString *control=option[@"control"];
  if([control isEqual:@"ANSISELECT"]||[control isEqual:@"DROPDOWN"]){
   id value=[option[@"choices"] containsObject:saved?:@""]?saved:option[@"default"];
   self.choiceMenu=parameterChoiceMenu(option,value);
  }else if([control isEqual:@"FILES"]){
   self.files=[saved isKindOfClass:NSArray.class]?[saved mutableCopy]:[NSMutableArray new];
  }else if([control isEqual:@"CHECKBOX"]){
   self.checkbox=check(option[@"label"],[([saved respondsToSelector:@selector(boolValue)]?saved:option[@"default"]) boolValue]);
  }else if(option[@"range"]){
   NSDictionary *values=parameterRange(option,saved);
   NSArray *bounds=option[@"range"];
   self.fixed=[[ParameterSlider alloc]initWithOption:option value:[values[@"fixed"] doubleValue]];
   self.lower=[[ParameterSlider alloc]initWithOption:bounds[0] value:[values[@"lower"] doubleValue]];
   self.upper=[[ParameterSlider alloc]initWithOption:bounds[1] value:[values[@"upper"] doubleValue]];
   NSString *title=[NSString stringWithFormat:@"Randomise %@",[option[@"label"] lowercaseString]];
   self.random=check(title,[values[@"random"] boolValue]);
   self.random.target=self;
   self.random.action=@selector(toggleRange:);
   __weak ParameterControl *weak=self;
   self.lower.change=^{
    ParameterControl *control=weak;
    if(control.lower.value>control.upper.value){
     control.upper.value=control.lower.value;
     control.lower.value=MIN(control.lower.value,control.upper.value);
    }
   };
   self.upper.change=^{
    ParameterControl *control=weak;
    if(control.lower.value>control.upper.value){
     control.lower.value=control.upper.value;
     control.upper.value=MAX(control.lower.value,control.upper.value);
    }
   };
  }else{
   id value=[saved respondsToSelector:@selector(doubleValue)]?saved:option[@"default"];
   self.fixed=[[ParameterSlider alloc]initWithOption:option value:[value doubleValue]];
  }
  self.initial=[self readValue];
 }
 return self;
}

-(void)refreshFiles {
 [self.fileMenu removeAllItems];
 if(self.files.count){
  for(NSString *path in self.files)[self.fileMenu addItemWithTitle:path];
 }else [self.fileMenu addItemWithTitle:@"No paths selected"];
 self.fileMenu.enabled=self.files.count>0;
 self.removeFile.enabled=self.files.count>0;
}

-(void)addFiles:(id)sender {
 NSOpenPanel *panel=[NSOpenPanel openPanel];
 panel.canChooseFiles=YES;
 panel.canChooseDirectories=[self.option[@"directories"] boolValue];
 panel.allowsMultipleSelection=YES;
 NSArray *extensions=self.option[@"extensions"];
 if(extensions.count)panel.allowedFileTypes=extensions;
 if([panel runModal]!=NSModalResponseOK)return;
 for(NSURL *url in panel.URLs)
  if(url.path.length&&![self.files containsObject:url.path])[self.files addObject:url.path];
 [self refreshFiles];
}

-(void)removeFile:(id)sender {
 NSInteger index=self.fileMenu.indexOfSelectedItem;
 if(index>=0&&(NSUInteger)index<self.files.count)[self.files removeObjectAtIndex:(NSUInteger)index];
 [self refreshFiles];
}

-(NSView *)view {
 NSStackView *stack=deckStack();
 stack.spacing=4;
 if(self.files){
  [stack addArrangedSubview:[NSTextField labelWithString:self.option[@"label"]]];
  self.fileMenu=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,0,390,26) pullsDown:NO];
  [self.fileMenu.widthAnchor constraintEqualToConstant:390].active=YES;
  NSButton *add=[NSButton buttonWithTitle:@"Add…" target:self action:@selector(addFiles:)];
  self.removeFile=[NSButton buttonWithTitle:@"Remove" target:self action:@selector(removeFile:)];
  NSStackView *row=[NSStackView stackViewWithViews:@[self.fileMenu,add,self.removeFile]];
  row.orientation=NSUserInterfaceLayoutOrientationHorizontal;
  row.alignment=NSLayoutAttributeCenterY;
  [self refreshFiles];
  [stack addArrangedSubview:row];
 }else if(self.choiceMenu){
  [stack addArrangedSubview:[NSTextField labelWithString:self.option[@"label"]]];
  [stack addArrangedSubview:self.choiceMenu];
 }else if(self.checkbox){
  [stack addArrangedSubview:self.checkbox];
 }else{
  self.fixedView=[self.fixed row];
  [stack addArrangedSubview:self.fixedView];
  if(self.random){
   [stack addArrangedSubview:self.random];
   NSStackView *range=deckStack();
   [range addArrangedSubview:[self.lower row]];
   [range addArrangedSubview:[self.upper row]];
   [stack addArrangedSubview:range];
   self.rangeView=range;
   [self toggleRange:nil];
  }
 }
 return stack;
}

-(void)toggleRange:(id)sender {
 BOOL random=self.random.state==NSControlStateValueOn;
 self.fixedView.hidden=random;
 self.rangeView.hidden=!random;
 if(self.tabStack)resizeDeckDocument(self.tabStack);
}

-(id)readValue {
 if(self.files)return [self.files copy];
 if(self.choiceMenu)return self.choiceMenu.selectedItem.representedObject;
 if(self.checkbox)return @(self.checkbox.state==NSControlStateValueOn);
 double fixed=[self.fixed commit];
 if(!self.random)return @(fixed);
 NSDictionary *input=@{@"random":@(self.random.state==NSControlStateValueOn),@"fixed":@(fixed),
                        @"lower":@([self.lower commit]),@"upper":@([self.upper commit])};
 return parameterRange(self.option,input);
}
@end

static const CGFloat TimelineHeight=62;
static const double TimelineLength = 30.0;

static double timelinePlayhead(double now,double started,double end) {
 double elapsed=now-started;
 return elapsed<0?0:(elapsed>end?end:elapsed);
}

// A nonblocking PTY may accept only part of a command.
static int timelineWrite(int fd,const char *bytes,size_t length,size_t *offset) {
 if(*offset==length)return 1;
 ssize_t sent=write(fd,bytes+*offset,length-*offset);
 if(sent>0)*offset+=(size_t)sent;
 else if(sent<0&&errno!=EAGAIN&&errno!=EWOULDBLOCK&&errno!=EINTR)return -1;
 return *offset==length;
}


static BOOL positionAxis(NSString *name){
 return [name isEqual:@"position-x"]||[name isEqual:@"position-y"];
}
static BOOL liveRC2(NSDictionary *item){
 if(![[item[@"path"] lastPathComponent] isEqual:@"rc2"])return NO;
 for(NSDictionary *o in helpOptions(item))
  if([o[@"name"] isEqual:@"position-x"]&&[o[@"control"] isEqual:@"SLIDER"])return YES;
 return NO;
}

static NSArray<NSDictionary *> *buildTimelineOptions(NSDictionary *item) {
 if(liveRC2(item)||[entryProfile(item)[@"liveSliders"] boolValue]){
  NSMutableArray *controls=[NSMutableArray new];
  for(NSDictionary *o in helpOptions(item))
   if([o[@"control"] isEqual:@"SLIDER"]&&![o[@"name"] isEqual:@"variation"])[controls addObject:o];
  return controls;
 }
 if(![[item[@"path"] lastPathComponent] isEqual:@"irisweave"])return @[];

 NSArray *names=@[@"yaw",@"inner-fringe",@"outer-fringe",@"line-fringe",@"straightness",
                  @"color-variation",@"gradient-variation",@"cell-aspect"];
 NSMutableArray *result=[NSMutableArray new];
 for(NSString *name in names)
  for(NSDictionary *option in helpOptions(item))
   if([option[@"name"] isEqual:name]&&[option[@"control"] isEqual:@"SLIDER"])
    [result addObject:option];
 return [result.firstObject[@"name"] isEqual:@"yaw"]?result:@[];
}

static NSArray<NSDictionary *> *timelineOptions(NSDictionary *item) {
 return item[@"_timelineOptions"]?:buildTimelineOptions(item);
}

// The destination marker determines whether the incoming segment ramps or holds.
static double markerSample(double t,double start,double a,double end,double b,int keyframe){
 if(t>=end)return b;
 if(!keyframe||t<=start)return a;
 return a+(b-a)*((t-start)/(end-start));
}

@interface AppletTimelineState : NSObject
@property(nonatomic,strong) NSMutableArray<NSDictionary *> *keys;
@property(nonatomic,strong) NSMutableDictionary<NSString *,NSNumber *> *draft;
@property(nonatomic,copy) NSDictionary<NSString *,NSNumber *> *origin;
@property(nonatomic,strong) NSMutableData *output;
@property(nonatomic) NSUInteger writeOffset, generation, nextKey;
@property(nonatomic) double head, started, nextDisplay;
@property(nonatomic) BOOL playing, hasArrivals;
@end

@implementation AppletTimelineState
-(instancetype)init {
 if((self=[super init])){
  _keys=[NSMutableArray new];
  _draft=[NSMutableDictionary new];
  _output=[NSMutableData new];
 }
 return self;
}
@end

@interface AppletTimelineTrack : NSView
@property(nonatomic) double head;
@property(nonatomic,strong) NSArray<NSDictionary *> *keys;
@property(nonatomic,copy) NSString *parameter;
@property(nonatomic,copy) void (^seek)(double,NSString *);
@end

@implementation AppletTimelineTrack
-(void)drawRect:(NSRect)dirty {
 CGFloat left=11,width=MAX(1,NSWidth(self.bounds)-22),mid=NSMidY(self.bounds)+2;
 [[NSColor quaternaryLabelColor] setFill];
 NSRectFill(NSMakeRect(left,mid-1,width,2));
 [[NSColor tertiaryLabelColor] setFill];
 for(int tick=0;tick<=6;tick++)
  NSRectFill(NSMakeRect(left+width*tick/6,mid-6,1,5));
 for(NSDictionary *key in self.keys){
  BOOL active=[key[@"parameter"] isEqual:self.parameter];
  CGFloat x=left+width*[key[@"time"] doubleValue]/TimelineLength;
  CGFloat y=mid+(active?0:-9);
  NSBezierPath *diamond=[NSBezierPath bezierPath];
  [diamond moveToPoint:NSMakePoint(x,y+4)];
  [diamond lineToPoint:NSMakePoint(x+4,y)];
  [diamond lineToPoint:NSMakePoint(x,y-4)];
  [diamond lineToPoint:NSMakePoint(x-4,y)];
  [diamond closePath];
  [(active?NSColor.controlAccentColor:NSColor.secondaryLabelColor) set];
  if([key[@"arrival"] boolValue]){diamond.lineWidth=1.5;[diamond stroke];}
  else [diamond fill];
 }
 [NSColor.labelColor setFill];
 NSRectFill(NSMakeRect(left+width*self.head/TimelineLength,mid-12,1,24));
}
-(void)seekWithEvent:(NSEvent *)event {
 NSPoint point=[self convertPoint:event.locationInWindow fromView:nil];
 double seconds=TimelineLength*MAX(0,MIN(1,(point.x-11)/MAX(1,NSWidth(self.bounds)-22)));
 // Click within the diamond, including markers in the secondary lane.
 if(event.type==NSEventTypeLeftMouseDown){
  CGFloat best=6;
  NSDictionary *hit=nil;
  for(NSDictionary *key in self.keys){
   CGFloat x=11+MAX(1,NSWidth(self.bounds)-22)*[key[@"time"] doubleValue]/TimelineLength;
   CGFloat y=NSMidY(self.bounds)+2+([key[@"parameter"] isEqual:self.parameter]?0:-9);
   CGFloat d=hypot(point.x-x,point.y-y);
   if(d<best){hit=key;best=d;}
  }
  if(hit&&self.seek){self.seek([hit[@"time"] doubleValue],hit[@"parameter"]);return;}
 }
 if(self.seek)self.seek(round(seconds*10)/10,nil);
}
-(void)mouseDown:(NSEvent *)event { [self seekWithEvent:event]; }
-(void)mouseDragged:(NSEvent *)event { [self seekWithEvent:event]; }
@end

@interface AppletTimelineView : NSVisualEffectView
@property(nonatomic,strong) AppletTimelineTrack *track;
@property(nonatomic,strong) NSPopUpButton *parameter;
@property(nonatomic,strong) NSSlider *value;
@property(nonatomic,strong) NSTextField *readout,*time;
@property(nonatomic,strong) NSButton *play,*key,*arrival,*remove,*close;
@end

@implementation AppletTimelineView
-(instancetype)initWithFrame:(NSRect)frame {
 if((self=[super initWithFrame:frame])){
  self.material=NSVisualEffectMaterialHUDWindow;
  self.blendingMode=NSVisualEffectBlendingModeWithinWindow;
  self.state=NSVisualEffectStateActive;
  _track=[[AppletTimelineTrack alloc]initWithFrame:NSZeroRect];
  _track.translatesAutoresizingMaskIntoConstraints=NO;
  [_track.heightAnchor constraintEqualToConstant:29].active=YES;
  _play=[NSButton buttonWithTitle:@"Play" target:nil action:NULL];
  [_play.widthAnchor constraintEqualToConstant:54].active=YES;
  _parameter=[[NSPopUpButton alloc]initWithFrame:NSZeroRect pullsDown:NO];
  [_parameter.widthAnchor constraintEqualToConstant:112].active=YES;
  _value=[NSSlider sliderWithValue:0 minValue:-80 maxValue:80 target:nil action:NULL];
  [_value.widthAnchor constraintGreaterThanOrEqualToConstant:54].active=YES;
  NSLayoutConstraint *preferredWidth=[_value.widthAnchor constraintEqualToConstant:AppletSliderWidth];
  preferredWidth.priority=NSLayoutPriorityDefaultHigh;
  preferredWidth.active=YES;
  [_value.widthAnchor constraintLessThanOrEqualToConstant:AppletSliderWidth].active=YES;
  [_value setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
  _readout=field(@"");
  _readout.alignment=NSTextAlignmentRight;
  _readout.font=[NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
  _readout.target=self;
  _readout.action=@selector(timelineReadoutChanged:);
  [_readout.widthAnchor constraintEqualToConstant:74].active=YES;
  _key=[NSButton buttonWithTitle:@"◆" target:nil action:NULL];
  _key.toolTip=@"Trigger Parameter Change";
  [_key setAccessibilityLabel:@"Trigger Parameter Change"];
  _arrival=[NSButton buttonWithTitle:@"◇" target:nil action:NULL];
  _arrival.toolTip=@"Set Keyframe";
  [_arrival setAccessibilityLabel:@"Set Keyframe"];
  _remove=[NSButton buttonWithTitle:@"−" target:nil action:NULL];
  _remove.toolTip=@"Delete Marker";
  [_remove setAccessibilityLabel:@"Delete Marker"];
  _close=[NSButton buttonWithTitle:@"×" target:nil action:NULL];
  [_close setAccessibilityLabel:@"Close timeline"];
  _time=[NSTextField labelWithString:@"0.0 s"];
  _time.font=[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
  [_time.widthAnchor constraintEqualToConstant:48].active=YES;
  for(NSButton *button in @[_key,_arrival,_remove,_close])
   [button.widthAnchor constraintEqualToConstant:27].active=YES;
  NSView *spacer=[NSView new];
  [spacer setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
  NSStackView *row=[NSStackView stackViewWithViews:@[_play,_time,_parameter,_value,_readout,_key,_arrival,_remove,spacer,_close]];
  row.orientation=NSUserInterfaceLayoutOrientationHorizontal;
  row.alignment=NSLayoutAttributeCenterY;
  row.spacing=4;
  row.translatesAutoresizingMaskIntoConstraints=NO;
  [self addSubview:_track];
  [self addSubview:row];
  [NSLayoutConstraint activateConstraints:@[
   [_track.widthAnchor constraintEqualToAnchor:self.widthAnchor constant:-16],
   [_track.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
   [_track.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:3],
   [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
   [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8],
   [row.bottomAnchor constraintEqualToAnchor:_track.topAnchor constant:-2]
  ]];
 }
 return self;
}
@end

@interface DeckSliderReadout : NSStackView
-(instancetype)initWithSlider:(NSSlider *)slider wholeNumbers:(BOOL)wholeNumbers suffix:(NSString *)suffix;
@end

@implementation DeckSliderReadout {
 NSTextField *_readout;
 BOOL _wholeNumbers;
 NSString *_suffix;
}
-(instancetype)initWithSlider:(NSSlider *)slider wholeNumbers:(BOOL)wholeNumbers suffix:(NSString *)suffix {
 if((self=[super initWithFrame:NSZeroRect])){
  _wholeNumbers=wholeNumbers;
  _suffix=[suffix copy];
  _readout=field(@"");
  _readout.font=[NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
  _readout.target=self;
  _readout.action=@selector(sliderChanged:);
  _readout.alignment=NSTextAlignmentRight;
  [_readout.widthAnchor constraintEqualToConstant:85].active=YES;
  self.orientation=NSUserInterfaceLayoutOrientationHorizontal;
  self.alignment=NSLayoutAttributeCenterY;
  [slider.widthAnchor constraintEqualToConstant:AppletSliderWidth].active=YES;
  [self addArrangedSubview:slider];
  [self addArrangedSubview:_readout];
  slider.target=self;
  slider.action=@selector(sliderChanged:);
  slider.continuous=YES;
  [self sliderChanged:slider];
 }
 return self;
}
-(void)sliderChanged:(id)sender {
 NSSlider *slider=(NSSlider *)self.arrangedSubviews.firstObject;
 double value=slider.doubleValue;
 if(sender==_readout){
  NSString *text=_readout.stringValue;
  if(_suffix.length&&[text hasSuffix:_suffix])
   text=[text substringToIndex:text.length-_suffix.length];
  NSScanner *scanner=[NSScanner scannerWithString:text];
  scanner.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  double typed;
  if([scanner scanDouble:&typed]&&scanner.isAtEnd&&isfinite(typed))value=typed;
 }
 value=steppedSliderValue(value,slider.minValue,slider.maxValue,
                          _wholeNumbers?1.0:0.01,slider.minValue);
 slider.doubleValue=value;
 _readout.stringValue=[compactSliderNumber(value,_wholeNumbers) stringByAppendingString:_suffix];
}
@end

static void sliderRow(NSStackView *stack,NSString *title,NSSlider *slider,BOOL wholeNumbers){
 [stack addArrangedSubview:[NSTextField labelWithString:title]];
 [stack addArrangedSubview:[[DeckSliderReadout alloc]initWithSlider:slider wholeNumbers:wholeNumbers suffix:@""]];
}

@interface ToyOptions:NSObject
@property(nonatomic,strong) NSSlider *respawn,*rcVariation;
@property(nonatomic,strong) NSButton *rcRandom,*rcBounce;
@property(nonatomic,strong) NSPopUpButton *rcPreset;
@property(nonatomic,strong) NSMutableDictionary *rcSliders;
@property(nonatomic,strong) NSPopUpButton *scaleMenu;
@property(nonatomic,strong) NSMutableArray<ParameterControl *> *parameters;
@property(nonatomic,strong) NSButton *enabled,*grab,*keywords,*caress;
@property(nonatomic,strong) NSSlider *caressInterval;
@property(nonatomic,strong) NSTextField *caressLabel;
@property(nonatomic,strong) NSView *caressRow;
-(void)updateCaress:(id)sender;
@property(nonatomic,strong) NSTextField *args,*binaryName,*respawnSeconds;
@property(nonatomic,strong) NSButton *flagsEnabled;
@property(nonatomic,copy) NSString *binary;
-(void)toggleFlags:(id)sender;
-(void)respawnChanged:(id)sender;
-(void)chooseBinary:(id)sender;
@property(nonatomic,copy) NSString *terms;
@property(nonatomic,strong) NSDictionary *promptInput;
-(void)editTerms:(id)sender;
@end
@implementation ToyOptions
-(void)chooseBinary:(id)sender {
 NSOpenPanel *panel=[NSOpenPanel openPanel];
 panel.title=@"Choose terminal executable";
 panel.message=@"Select an arm64 terminal-based binary.";
 panel.prompt=@"Choose";
 panel.canChooseFiles=YES;
 panel.canChooseDirectories=NO;
 panel.allowsMultipleSelection=NO;
 panel.directoryURL=[NSURL fileURLWithPath:self.binary.stringByDeletingLastPathComponent isDirectory:YES];
 if([panel runModal]!=NSModalResponseOK)return;
 NSString *path=resolveBinary(panel.URL.path);
 NSArray *builtIns=@[@"pixelglyph",@"rc2"];
 for(NSString *name in profileCatalog()[@"applets"]){
  if(appletProfile(name)[@"promptInput"])builtIns=[builtIns arrayByAddingObject:name];
 }
 NSString *oldName=self.binary.lastPathComponent;
 NSString *newName=path.lastPathComponent;
 BOOL sameControls=[newName isEqual:oldName] ||
                   (newName && ![builtIns containsObject:oldName] && ![builtIns containsObject:newName]);
 if(!path||!sameControls){
  NSAlert *alert=[NSAlert new];
  alert.messageText=@"Choose a compatible executable";
  alert.informativeText=@"Choose an executable with the same applet controls, or add it with the + button.";
  [alert runModal];
  return;
 }
 if([self.binary isEqual:path])return;
 self.binary=path;
 self.binaryName.stringValue=newName;
 [NSApp.modalWindow makeFirstResponder:nil];
 [NSApp stopModalWithCode:DeckReloadApplet];
}
-(void)respawnChanged:(id)sender {
 double value=sender==self.respawn?expm1(self.respawn.doubleValue):self.respawnSeconds.doubleValue;
 NSInteger seconds=(NSInteger)steppedSliderValue(value,0,3600,1,0);
 self.respawn.doubleValue=log1p(seconds);
 self.respawnSeconds.integerValue=seconds;
}
-(void)toggleFlags:(id)sender {
 self.args.enabled=self.flagsEnabled.state==NSControlStateValueOn;
}
-(void)updateCaress:(id)sender {
 BOOL enabled=self.caress.state==NSControlStateValueOn;
 self.caressLabel.hidden=!enabled;
 self.caressRow.hidden=!enabled;
 NSView *stack=self.caressLabel.superview;
 if([stack isKindOfClass:NSStackView.class])resizeDeckDocument((NSStackView *)stack);
}
-(void)editTerms:(id)sender{NSAlert *a=[NSAlert new];a.messageText=self.promptInput[@"label"];a.informativeText=self.promptInput[@"editorHint"];NSTextField *f=field(self.terms);a.accessoryView=f;[a addButtonWithTitle:@"Save"];[a addButtonWithTitle:@"Cancel"];if([a runModal]==NSAlertFirstButtonReturn)self.terms=f.stringValue;}

@end
static NSArray *rcSpecs(void){return @[
 @[@"yaw-amplitude",@"Yaw amplitude (degrees; preset 2 only)",@180,@0,@180],
 @[@"yaw-period",@"Yaw period (seconds)",@8,@2,@120],
 @[@"yaw-damping",@"Yaw damping",@.12,@.01,@2],
 @[@"z-depth",@"Z depth",@.8,@0,@1.5],
 @[@"z-period",@"Z period (seconds)",@30,@2,@120],
 @[@"z-damping",@"Z damping",@.12,@.01,@2],
 @[@"tumble-speed",@"Tumble speed (degrees/sec)",@0,@0,@360]];}
static NSDictionary *serializeToy(NSDictionary *original,ToyOptions *o) {
 NSMutableDictionary *item=[original mutableCopy];item[@"path"]=o.binary;item[@"flagsEnabled"]=@(o.flagsEnabled.state==NSControlStateValueOn);item[@"enabled"]=@(o.enabled.state==NSControlStateValueOn);item[@"flags"]=o.args.stringValue;item[@"scale"]=@(o.scaleMenu.indexOfSelectedItem);[item removeObjectForKey:@"args"];
 if(o.keywords)item[o.promptInput[@"termsSetting"]]=o.terms;
 NSMutableDictionary *values=[original[@"parameters"] mutableCopy]?:[NSMutableDictionary new];
 for(ParameterControl *parameter in o.parameters){
  id value=[parameter readValue];
  if(value&&![value isEqual:parameter.initial])values[parameter.option[@"name"]]=value;
 }
 if(values.count)item[@"parameters"]=values;
 item[@"respawn"]=@(MAX(0,MIN(3600,o.respawnSeconds.integerValue)));if(o.rcPreset){item[@"rcPreset"]=@(o.rcPreset.indexOfSelectedItem+1);NSMutableDictionary *motion=[NSMutableDictionary new];for(NSString *key in o.rcSliders)motion[key]=@([o.rcSliders[key] doubleValue]);item[@"rcMotion"]=motion;item[@"rcBounce"]=@(o.rcBounce.state==NSControlStateValueOn);item[@"rcRandom"]=@(o.rcRandom.state==NSControlStateValueOn);item[@"rcVariation"]=@(o.rcVariation.doubleValue);}if(o.grab){item[@"grab"]=@(o.grab.state==NSControlStateValueOn);item[@"caress"]=@(o.caress.state==NSControlStateValueOn);item[@"caressInterval"]=@(o.caressInterval.integerValue);}
 return item;
}

static NSDictionary *processSettings(NSDictionary *item) {
 NSMutableDictionary *settings=[item mutableCopy];
 [settings removeObjectsForKeys:@[AppletIDKey,@"enabled",@"respawn",@"scale"]];
 [settings removeObjectsForKeys:@[@"args",@"flags",@"flagsEnabled",@"_helpOptions",@"_timelineOptions",@"parameters"]];
 settings[@"argv"]=configuredFlags(item);
 settings[@"helpArguments"]=helpArguments(item);
 return settings;
}

static NSArray *aspectNames(void){return @[@"Fit window",@"16:9",@"4:3",@"1:1",@"9:16",@"3:2",@"16:10",@"21:9",@"4:5"];}
static NSArray *rateNames(void){return @[@"Automatic (up to 60)",@"24 FPS",@"25 FPS",@"30 FPS",@"50 FPS",@"60 FPS",@"120 FPS"];}
static NSArray *scaleNames(void){return @[@"100%",@"75%",@"50%",@"25%"];}
static NSInteger outputIndex(NSDictionary *cfg,NSString *key,NSArray *choices){
 NSInteger index=[cfg[key] integerValue];
 return index>=0&&index<(NSInteger)choices.count?index:0;
}
static NSPopUpButton *outputMenu(NSStackView *stack,NSString *label,NSArray *names,NSInteger index){
 NSPopUpButton *menu=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,0,240,26) pullsDown:NO];
 [menu addItemsWithTitles:names];
 [menu selectItemAtIndex:index];
 [stack addArrangedSubview:[NSTextField labelWithString:label]];
 [stack addArrangedSubview:menu];
 return menu;
}

@interface TileEditor : NSView
@property(nonatomic,weak) Host *owner;
@end
@implementation TileEditor
-(BOOL)isFlipped{return YES;}
-(void)drawRect:(NSRect)dirty{[self.owner paintTiles];}
-(void)mouseDown:(NSEvent *)e{[self.owner editTile:e];}
-(void)mouseDragged:(NSEvent *)e{[self.owner editTile:e];}
-(void)mouseUp:(NSEvent *)e{[self.owner editTile:e];}
@end

@implementation Host
-(void)installPaneBar:(NSView *)root {
 paneBar=[[NSView alloc]initWithFrame:NSZeroRect];
 [root addSubview:paneBar];
 tileEditor=[TileEditor new];
 tileEditor.owner=self;
 tileEditor.hidden=YES;
 [root addSubview:tileEditor];
 NSArray *titles=@[@"Panes",@"+ Right",@"+ Below",@"Reset",@"React…"];
 CGFloat x=6;
 for(NSInteger i=0;i<5;i++){
  NSButton *b=[NSButton buttonWithTitle:titles[i] target:self action:@selector(paneButton:)];
  b.tag=i;
  b.frame=NSMakeRect(x,3,82,28);
  x+=83;
  [paneBar addSubview:b];
  if(i==0)editButton=b;
  if(i==4)reactButton=b;
 }
 paneHint=[NSTextField labelWithString:@""];
 [paneBar addSubview:paneHint];
 paneBar.toolTip=@"Select a tile to split. Drag a line to resize or drag a tile onto another to swap. Reset restores automatic tiling.";
 pickedTile=dragTile=dragLine=-1;
}
-(void)updateTiles:(NSArray *)base {
 NSMutableArray *owners=[NSMutableArray new];
 for(NSNumber *index in base)[owners addObject:terms[index.unsignedIntegerValue]];
 if(![tileOwners isEqualToArray:owners]||![tileIndices isEqualToArray:base]){
  tileOwners=[owners copy];tileIndices=[base copy];
  manualTiles=NO;dragTile=dragLine=pickedTile=-1;
 }
 int n=(int)base.count;
 if(!manualTiles){
  mosaic.used=0;
  int ids[MaxPanes];
  for(int j=0;j<n;j++)ids[j]=[base[j] intValue];
  if(n)seedTiles(&mosaic,ids,n,n<=2?1:n<=6?2:3,n==3&&scenic,
                 randomize||(n==3&&scenic)?split/100.:0,
                 randomize||(n==3&&scenic)?left/100.:0);
  if(pickedTile<0)for(int i=0;i<mosaic.used;i++)if(mosaic.t[i].first<0){pickedTile=i;break;}
 }
 if(mosaic.used){
  placeTiles(&mosaic,0,0,0,cols,rows);
  for(int i=0;i<mosaic.used;i++){
   Tile p=mosaic.t[i];
   if(manualTiles&&p.first<0&&p.term>=0)rects[p.term]=NSMakeRect(p.x,p.y,p.w,p.h);
  }
 }
 for(id b in paneBar.subviews)if([b isKindOfClass:NSButton.class]&&([b tag]==1||[b tag]==2))
  ((NSButton *)b).enabled = pickedTile >= 0 && mosaic.used < 2 * MaxPanes - 1;
 tileEditor.needsDisplay=YES;
}
-(void)paneButton:(NSButton *)b {
 if(editing)return;
 if(b==reactButton){[self chooseReaction];return;}
 mousePane=-1;
 if(b.tag==3){
  manualTiles=NO;pickedTile=dragLine=dragTile=-1;
 }else{
  tileEditor.hidden=b.tag==0?!tileEditor.hidden:NO;
  if(b.tag==1||b.tag==2){
   int next=addBlank(&mosaic,pickedTile,b.tag==1);
   if(next<0){NSBeep();return;}
   manualTiles=YES;pickedTile=next;
  }
 }
 editButton.title=tileEditor.hidden?@"Panes":@"Done";
 paneHint.stringValue=tileEditor.hidden?@"":@"Drag a divider to resize  ·  Drop on a tile to swap";
 [self layout];
}
-(NSRect)tileFrame:(int)i {
 Tile p=mosaic.t[i];
 CGFloat dx=NSWidth(tileEditor.bounds)/cols,dy=NSHeight(tileEditor.bounds)/rows;
 return NSMakeRect(p.x*dx,p.y*dy,p.w*dx,p.h*dy);
}
-(NSRect)divider:(int)i radius:(CGFloat)d {
 Tile p=mosaic.t[i];
 NSRect r=[self tileFrame:p.first];
 return p.vertical?NSMakeRect(NSMaxX(r)-d,NSMinY(r),2*d,NSHeight(r)):
                   NSMakeRect(NSMinX(r),NSMaxY(r)-d,NSWidth(r),2*d);
}
-(void)paintTiles {
 if(!cols||!rows)return;
 for(int i=0;i<mosaic.used;i++){
  Tile p=mosaic.t[i];
  if(p.first>=0)continue;
  NSRect r=[self tileFrame:i];
  [NSGraphicsContext saveGraphicsState];NSRectClip(r);
  [[NSColor colorWithWhite:0 alpha:.32] setFill];NSRectFillUsingOperation(r,NSCompositingOperationSourceOver);
  if(i==pickedTile){
   [NSColor.systemTealColor setFill];NSFrameRectWithWidth(NSInsetRect(r,2,2),3);
  }
  NSString *title=p.term<0?@"Empty":[self paneTitle:p.term];
  [title drawAtPoint:NSMakePoint(NSMinX(r)+10,NSMinY(r)+9)
      withAttributes:@{NSForegroundColorAttributeName:NSColor.whiteColor,NSBackgroundColorAttributeName:NSColor.blackColor,NSFontAttributeName:[NSFont boldSystemFontOfSize:13]}];
  [NSGraphicsContext restoreGraphicsState];
 }
 [NSColor.systemTealColor setFill];
 for(int i=0;i<mosaic.used;i++)if(mosaic.t[i].first>=0)NSRectFill([self divider:i radius:1.5]);
}
-(void)editTile:(NSEvent *)e {
 if(editing||!mosaic.used)return;
 NSPoint pt=[tileEditor convertPoint:e.locationInWindow fromView:nil];
 int hit=-1;
 for(int i=0;i<mosaic.used;i++)
  if(mosaic.t[i].first<0&&NSPointInRect(pt,[self tileFrame:i]))hit=i;
 if(e.type==NSEventTypeLeftMouseDown){
  dragTile=dragLine=-1;
  for(int i=0;i<mosaic.used;i++)if(mosaic.t[i].first>=0&&NSPointInRect(pt,[self divider:i radius:5])){
   dragLine=i;return;
  }
  if(hit>=0)pickedTile=dragTile=hit;
 }else if(dragLine>=0&&e.type==NSEventTypeLeftMouseDragged){
  Tile *p=&mosaic.t[dragLine];
  NSRect r=[self tileFrame:dragLine];
  double f=p->vertical?(pt.x-NSMinX(r))/MAX(1,NSWidth(r)):(pt.y-NSMinY(r))/MAX(1,NSHeight(r));
  p->ratio=MAX(0,MIN(1,f));manualTiles=YES;
  [self layout];
 }else if(e.type==NSEventTypeLeftMouseUp){
  if(dragTile>=0&&hit>=0&&hit!=dragTile){
   int old=mosaic.t[hit].term;
   mosaic.t[hit].term=mosaic.t[dragTile].term;
   mosaic.t[dragTile].term=old;
   pickedTile=hit;manualTiles=YES;
   [self layout];
  }
  dragTile=dragLine=-1;
 }
 tileEditor.needsDisplay=YES;
}

-(void)readSessionSettings:(NSDictionary *)cfg {
 scenic=cfg[@"scenic"]?[cfg[@"scenic"] boolValue]:YES;
 carnivalMode=[cfg[@"carnivalMode"] boolValue];
 positionKeys=scenic&&[cfg[@"positionKeys"] boolValue];
 outputAspect=outputIndex(cfg,@"outputAspect",aspectNames());
 outputRate=outputIndex(cfg,@"syphonRate",rateNames());
 previewDivisor=MAX(1,MIN(4,[cfg[@"previewDivisor"] integerValue]));
 outputScale=outputIndex(cfg,@"syphonScale",scaleNames());
 randomize=carnivalMode && (cfg[@"randomize"]?[cfg[@"randomize"] boolValue]:YES);
 if(!randomize)split=left=50;
 jitter=[cfg[@"jitter"] boolValue];
 interval=cfg[@"interval"]?[cfg[@"interval"] doubleValue]:30;
 variation=[cfg[@"variation"] doubleValue];
 resolution=MAX(1,MIN(10,[cfg[@"resolution"] doubleValue]));
 performance=MAX(0,MIN(2,[cfg[@"performance"] integerValue]));
 smooth=[cfg[@"smooth"] boolValue];
}

-(void)loadParameters:(NSMutableArray *)catalog window:(NSWindow *)owner {
 if(!parameterHelp)parameterHelp=[AppletHelp new];
 NSDictionary *metadata=[parameterHelp parametersForPaths:[catalog valueForKey:@"path"] window:owner];
 for(NSUInteger i=0;i<catalog.count;i++){
  NSMutableDictionary *entry=[catalog[i] mutableCopy];
  NSString *path=entry[@"path"];
  entry[@"_helpOptions"]=path?metadata[path]:nil;
  migrateRCParameters(entry);
  // AppletHelp validates the plist against the binary. Derive these once per load.
  entry[@"_timelineOptions"]=[buildTimelineOptions(entry) copy];
  catalog[i]=entry;
 }
}

-(BOOL)configure {
 NSDictionary *savedConfiguration=loadSavedConfiguration();
 NSDictionary *cfg=savedConfiguration?:@{};
 BOOL resumeSession=!editing&&!showControlDeck&&savedConfiguration!=nil;
 showControlDeck=NO;
 NSMutableArray<NSDictionary *> *catalog=[identifiedCatalog(mergeLocalAppletEntries(migrateProfiles(migrateRC(cfg[@"toys"]?:oldDefaults())))) mutableCopy];
 NSMutableArray<NSString *> *recent=[NSMutableArray new];
 if([cfg[@"recentApplets"] isKindOfClass:NSArray.class])
  for(id path in cfg[@"recentApplets"])if([path isKindOfClass:NSString.class]&&recent.count<10)[recent addObject:path];

 NSInteger aspectIndex=outputIndex(cfg,@"outputAspect",aspectNames());
 NSInteger rateIndex=outputIndex(cfg,@"syphonRate",rateNames());
 NSInteger previewIndex=MAX(0,MIN(3,[cfg[@"previewDivisor"] integerValue]-1));
 NSInteger scaleIndex=outputIndex(cfg,@"syphonScale",scaleNames());
 BOOL draftPosition=[cfg[@"positionKeys"] boolValue];
 BOOL draftScenic=cfg[@"scenic"]?[cfg[@"scenic"] boolValue]:YES;
 BOOL draftRandom=cfg[@"randomize"]?[cfg[@"randomize"] boolValue]:YES;
 BOOL draftCarnival=[cfg[@"carnivalMode"] boolValue];
 BOOL draftJitter=[cfg[@"jitter"] boolValue],draftSmooth=[cfg[@"smooth"] boolValue];
 double draftInterval=cfg[@"interval"]?[cfg[@"interval"] doubleValue]:30;
 double draftVariation=[cfg[@"variation"] doubleValue];
 double draftResolution=MAX(1,MIN(10,[cfg[@"resolution"] doubleValue]));
 NSInteger draftPerformance=MAX(0,MIN(2,[cfg[@"performance"] integerValue]));
 if(resumeSession){
  [self loadParameters:catalog window:nil];
  NSUInteger enabled=0;
  for(NSDictionary *item in catalog){
   if(![item[@"enabled"] boolValue])continue;
   enabled++;
   NSString *problem=configurationError(item);
   if(problem){
    NSLog(@"Saved applet %@ needs attention: %@",item[@"path"],problem);
    resumeSession=NO;
   }
  }
  resumeSession=resumeSession&&enabled>0&&enabled<=MaxPanes;
 }
 NSWindow *deck=nil;
 if(!resumeSession){
 NSInteger preferredTab=-1;
 if(settingsAppletID){
  NSUInteger index=[catalog indexOfObjectPassingTest:^BOOL(id entry,NSUInteger idx,BOOL *stop){
   return [entry[AppletIDKey] isEqual:settingsAppletID];
  }];
  if(index!=NSNotFound)preferredTab=(NSInteger)index;
  else{
   // A Save Only removal can leave the applet running in the current session.
   for(NSDictionary *item in selected){
    if([item[AppletIDKey] isEqual:settingsAppletID]){
     preferredTab=(NSInteger)catalog.count;
     [catalog addObject:item];
     break;
    }
   }
  }
 }
 deck=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,820,650) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
 deck.title=@"Metallity — Control Deck";
 deck.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
 deck.releasedWhenClosed=NO;
 if(editing&&(window.styleMask&NSWindowStyleMaskFullScreen))
  deck.collectionBehavior=NSWindowCollectionBehaviorFullScreenAuxiliary;
 [deck center];
 while(YES){
 [self loadParameters:catalog window:deck.isVisible?deck:(window?:deck)];
 NSView *root=[[NSView alloc]initWithFrame:NSMakeRect(0,0,820,650)];NSTextField *heading=[NSTextField labelWithString:@"METALLITY"];heading.font=[NSFont systemFontOfSize:32 weight:NSFontWeightHeavy];heading.frame=NSMakeRect(26,584,500,44);[root addSubview:heading];NSTextField *sub=[NSTextField labelWithString:[@"CONTROL DECK   /   " stringByAppendingString:communityRelease()]];sub.font=[NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium];sub.textColor=NSColor.secondaryLabelColor;sub.frame=NSMakeRect(28,563,500,20);[root addSubview:sub];
 NSTabView *tabs=[[NSTabView alloc]initWithFrame:NSMakeRect(20,76,780,425)];tabs.tabViewType=NSNoTabsNoBorder;[root addSubview:tabs];NSStackView *stack=nil;NSMutableArray *options=[NSMutableArray new],*formDefaults=[NSMutableArray new];DeckActions *actions=[DeckActions new];
 for(NSDictionary *item in catalog){stack=deckStack();ToyOptions *o=[ToyOptions new];[options addObject:o];NSString *n=[item[@"path"] lastPathComponent];NSString *title=n;o.enabled=check(title,[item[@"enabled"] boolValue]);o.args=field(flagText(item));[stack addArrangedSubview:o.enabled];o.binary=item[@"path"];
 NSString *toyVersion=[parameterHelp versionForPath:item[@"path"]];
 NSString *binaryLabel=toyVersion.length?[NSString stringWithFormat:@"%@   ·   Version %@",n,toyVersion]:n;
 o.binaryName=[NSTextField labelWithString:binaryLabel];
 NSButton *choose=[NSButton buttonWithTitle:@"Choose…" target:o action:@selector(chooseBinary:)];
 NSStackView *binaryRow=[NSStackView stackViewWithViews:@[o.binaryName,choose]];
 binaryRow.orientation=NSUserInterfaceLayoutOrientationHorizontal;
 binaryRow.alignment=NSLayoutAttributeCenterY;
 [stack addArrangedSubview:[NSTextField labelWithString:@"Executable"]];
 [stack addArrangedSubview:binaryRow];
 o.flagsEnabled=check(@"Use optional command-line flags", usesFlags(item));
 o.flagsEnabled.target=o;
 o.flagsEnabled.action=@selector(toggleFlags:);
 o.args.placeholderString=@"Example: --label \"night sky\"";
 [o.args.widthAnchor constraintEqualToConstant:480].active=YES;
 [o toggleFlags:nil];
 [stack addArrangedSubview:o.flagsEnabled];
 [stack addArrangedSubview:o.args];
 o.scaleMenu=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,0,260,26) pullsDown:NO];[o.scaleMenu addItemsWithTitles:@[@"Auto — readable at any density",@"Native — 1×",@"Duplex — 2×",@"Triplex — 3×",@"Quad — 4×"]];[o.scaleMenu selectItemAtIndex:defaultScale(item)];[stack addArrangedSubview:[NSTextField labelWithString:@"PTY display multiplexer"]];[stack addArrangedSubview:o.scaleMenu];
 NSDictionary *profile=entryProfile(item);
 o.parameters=[NSMutableArray new];
 for(NSDictionary *option in helpOptions(item)){
  if(liveRC2(item)&&positionAxis(option[@"name"]))continue;
  ParameterControl *parameter=[[ParameterControl alloc]initWithOption:option item:item];
  parameter.tabStack=stack;
  if(timelineOptions(item).count&&
     [option[@"control"] isEqual:@"SLIDER"]){
   __weak Host *weakHost=self;
   __weak ParameterControl *weakParameter=parameter;
   NSString *optionName=option[@"name"];
   NSString *appletID=item[AppletIDKey];
   parameter.fixed.change=^{
    Host *host=weakHost;
    ParameterControl *control=weakParameter;
    if(!host||!control)return;
    NSUInteger active=[host->selected indexOfObjectPassingTest:^BOOL(NSDictionary *entry,NSUInteger index,BOOL *stop){
     return [entry[AppletIDKey] isEqual:appletID]&&
            timelineOptions(entry).count>0;
    }];
    if(active==NSNotFound||active>=host->terms.count)return;
    Term *term=host->terms[active];
    if(term->fd<0)return;
    NSString *line=[NSString stringWithFormat:@"set %@ %@\n",optionName,
                    [@(control.fixed.value) stringValue]];
    NSData *data=[line dataUsingEncoding:NSUTF8StringEncoding];
    if(data.length)write(term->fd,data.bytes,data.length);
    if(!term.liveValues)term.liveValues=[NSMutableDictionary new];
    term.liveValues[optionName]=@(control.fixed.value);
    if(term==host->liveTerm&&[host->liveControl.option[@"name"] isEqual:optionName])
     host->liveControl.fixed.value=control.fixed.value;
   };
  }
  [stack addArrangedSubview:parameter.view];
  [o.parameters addObject:parameter];
 }
 o.promptInput=profile[@"promptInput"];
 if(o.promptInput){
  o.terms=item[o.promptInput[@"termsSetting"]]?:o.promptInput[@"defaultTerms"];
  o.keywords=[NSButton buttonWithTitle:o.promptInput[@"label"] target:o action:@selector(editTerms:)];
  [stack addArrangedSubview:o.keywords];
 }
 o.respawn=[NSSlider sliderWithValue:log1p([item[@"respawn"] doubleValue]) minValue:0 maxValue:log1p(3600) target:o action:@selector(respawnChanged:)];
 o.respawn.continuous=YES;
 [o.respawn.widthAnchor constraintEqualToConstant:AppletSliderWidth].active=YES;
 o.respawnSeconds=field([NSString stringWithFormat:@"%g",[item[@"respawn"] doubleValue]]);
 o.respawnSeconds.target=o;
 o.respawnSeconds.action=@selector(respawnChanged:);
 [o.respawnSeconds.widthAnchor constraintEqualToConstant:64].active=YES;
 [o respawnChanged:o.respawnSeconds];
 NSStackView *respawnRow=[NSStackView stackViewWithViews:@[o.respawn,o.respawnSeconds]];
 respawnRow.orientation=NSUserInterfaceLayoutOrientationHorizontal;
 respawnRow.alignment=NSLayoutAttributeCenterY;
 [stack addArrangedSubview:[NSTextField labelWithString:@"Respawn interval (seconds; 0 = off)"]];
 [stack addArrangedSubview:respawnRow];
 if(legacyRC2(item)){o.rcPreset=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,0,300,26) pullsDown:NO];[o.rcPreset addItemsWithTitles:@[@"Scenic 1 — continuous",@"Scenic 2 — oscillating"]];[o.rcPreset selectItemAtIndex:[item[@"rcPreset"] integerValue]==2?1:0];[stack addArrangedSubview:o.rcPreset];o.rcSliders=[NSMutableDictionary new];for(NSArray *spec in rcSpecs()){NSString *key=spec[0];NSSlider *sl=[NSSlider sliderWithValue:[(item[@"rcMotion"][key]?:spec[2]) doubleValue] minValue:[spec[3] doubleValue] maxValue:[spec[4] doubleValue] target:nil action:nil];o.rcSliders[key]=sl;sliderRow(stack,spec[1],sl,[key hasSuffix:@"period"]||[key isEqual:@"yaw-amplitude"]);}o.rcBounce=check(@"DVD edge bouncing",item[@"rcBounce"]?[item[@"rcBounce"] boolValue]:YES);[stack addArrangedSubview:o.rcBounce];o.rcRandom=check(@"Random variation on each launch",[item[@"rcRandom"] boolValue]);[stack addArrangedSubview:o.rcRandom];o.rcVariation=[NSSlider sliderWithValue:item[@"rcVariation"]?[item[@"rcVariation"] doubleValue]:15 minValue:0 maxValue:100 target:nil action:nil];sliderRow(stack,@"Variation ± percent",o.rcVariation,YES);o.grab=check(@"Enable cursor manipulation",[item[@"grab"] boolValue]);[stack addArrangedSubview:o.grab];o.caress=check(@"Hypercaresse — gentle automatic dragging",[item[@"caress"] boolValue]);o.caress.target=o;o.caress.action=@selector(updateCaress:);o.caressLabel=[NSTextField labelWithString:@"Gesture burst interval (seconds)"];
 o.caressInterval=[NSSlider sliderWithValue:item[@"caressInterval"]?MAX(1,MIN(300,[item[@"caressInterval"] doubleValue])):30 minValue:1 maxValue:300 target:nil action:nil];
 o.caressRow=[[DeckSliderReadout alloc]initWithSlider:o.caressInterval wholeNumbers:YES suffix:@""];
 for(NSView *control in @[o.caress,o.caressLabel,o.caressRow])[stack addArrangedSubview:control];
 [o updateCaress:nil];}deckTab(tabs,title,stack);[formDefaults addObject:serializeToy(item,o)];}
 stack=deckStack();
 NSSlider *res=[NSSlider sliderWithValue:draftResolution minValue:1 maxValue:10 target:nil action:nil];
 res.numberOfTickMarks=10;
 res.allowsTickMarkValuesOnly=YES;
 [stack addArrangedSubview:[NSTextField labelWithString:@"Resolution (terminal grid density)"]];
 [stack addArrangedSubview:[[DeckSliderReadout alloc]initWithSlider:res wholeNumbers:YES suffix:@"×"]];
 NSButton *sc=check(@"Scenic (rc2 overlay); off = fixed tiling",draftScenic);
 NSButton *cm=check(@"Carnival mode - respawn all applets on interval",draftCarnival);
 NSButton *ra=check(@"Randomise pane sizes",draftRandom);
 NSButton *ji=check(@"Random timeout variation",draftJitter);
 NSTextField *iv=field([NSString stringWithFormat:@"%g",draftInterval]);
 NSTextField *va=field([NSString stringWithFormat:@"%g",draftVariation]);
 NSPopUpButton *ratioMenu=outputMenu(stack,@"Preview and output aspect ratio",aspectNames(),aspectIndex);
 [stack addArrangedSubview:sc];
 NSButton *xy=check(@"Enable RC2 X/Y keyframes in Scenic",draftPosition);
 actions.positionControl=xy;
 [stack addArrangedSubview:xy];
 [stack addArrangedSubview:cm];
 NSStackView *resizeStack=deckStack();
 resizeStack.spacing=6;
 NSTextField *variationLabel=[NSTextField labelWithString:@"Maximum variation ± seconds"];
 for(NSView *v in @[ra,[NSTextField labelWithString:@"Rearrange/restart interval (seconds)"],iv,ji,variationLabel,va])
  [resizeStack addArrangedSubview:v];
 NSBox *resizeBox=[[NSBox alloc]initWithFrame:NSMakeRect(0,0,640,190)];
 resizeBox.title=@"Byobu resizing";
 resizeBox.contentViewMargins=NSMakeSize(12,10);
 resizeBox.contentView=resizeStack;
 [resizeBox.widthAnchor constraintEqualToConstant:640].active=YES;
 actions.resizeHeight=[resizeBox.heightAnchor constraintEqualToConstant:190];
 actions.resizeHeight.active=YES;
 [stack addArrangedSubview:resizeBox];
 actions.resizePane=resizeBox;
 actions.resizeStack=stack;
 actions.variationViews=@[variationLabel,va];
 ji.target=actions;
 ji.action=@selector(toggleVariation:);
 [actions toggleVariation:ji];
 cm.target=actions;
 cm.action=@selector(toggleCarnival:);
 [actions toggleCarnival:cm];
 NSPopUpButton *perf=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,0,300,26) pullsDown:NO];[perf addItemsWithTitles:@[@"Balanced — 30 FPS",@"Performance — 60 FPS",@"Overdrive — 120 FPS"]];[perf selectItemAtIndex:draftPerformance];[stack addArrangedSubview:[NSTextField labelWithString:@"Renderer performance"]];[stack addArrangedSubview:perf];NSButton *filter=check(@"Smooth glyph interpolation (linear filtering)",draftSmooth);[stack addArrangedSubview:filter];
 NSPopUpButton *rateMenu=outputMenu(stack,@"Syphon publish rate",rateNames(),rateIndex);
 NSPopUpButton *previewMenu=outputMenu(stack,@"Local preview during Syphon output",@[@"Every frame",@"Every second frame",@"Every third frame",@"Every fourth frame"],previewIndex);
 NSPopUpButton *scaleMenu=outputMenu(stack,@"Syphon render scale",scaleNames(),scaleIndex);
 DeckPreview *preview=[[DeckPreview alloc]initWithFrame:NSMakeRect(0,0,400,150)];[preview.widthAnchor constraintEqualToConstant:400].active=YES;[preview.heightAnchor constraintEqualToConstant:150].active=YES;preview.scenic=draftScenic;actions.preview=preview;actions.overlayControl=sc;NSMutableArray *rc2Controls=[NSMutableArray new];for(NSUInteger i=0;i<catalog.count;i++)if([[catalog[i][@"path"] lastPathComponent] isEqual:@"rc2"]){NSButton *b=((ToyOptions *)options[i]).enabled;b.target=actions;b.action=@selector(refreshOverlay:);[rc2Controls addObject:b];}actions.rc2Controls=rc2Controls;[actions refreshOverlay:nil];sc.target=actions;sc.action=@selector(layout:);[stack insertArrangedSubview:preview atIndex:0];deckTab(tabs,@"Layout",stack);
 actions.tabs=tabs;actions.tabButtons=[NSMutableArray new];
 NSScrollView *bar=[[AppletTabStrip alloc]initWithFrame:NSMakeRect(20,506,780,48)];bar.drawsBackground=NO;bar.hasHorizontalScroller=YES;bar.autohidesScrollers=NO;[root addSubview:bar];
 NSStackView *strip=[NSStackView stackViewWithViews:@[]];strip.orientation=NSUserInterfaceLayoutOrientationHorizontal;strip.alignment=NSLayoutAttributeCenterY;strip.spacing=6;
 for(NSInteger j=-1;j<(NSInteger)catalog.count;j++){
 NSInteger idx=j<0?(NSInteger)catalog.count:j;NSString *label=j<0?@"Layout":[tabs tabViewItemAtIndex:idx].label;
 NSButton *tab=[NSButton buttonWithTitle:label target:actions action:@selector(selectToy:)];tab.tag=idx;tab.bezelStyle=NSBezelStyleTexturedRounded;[tab setButtonType:NSButtonTypePushOnPushOff];[actions.tabButtons addObject:tab];
 NSStackView *group=[NSStackView stackViewWithViews:@[tab]];group.orientation=NSUserInterfaceLayoutOrientationHorizontal;group.spacing=1;
 if(j>=0){
  NSMenu *context=[NSMenu new];
  context.autoenablesItems=NO;
  NSArray *titles=@[@"Duplicate Applet",@"Close Applet",@"Reset Settings"];
  SEL commands[]={@selector(duplicateToy:),@selector(removeToy:),@selector(resetToy:)};
  for(NSUInteger k=0;k<titles.count;k++){
   NSMenuItem *action=[[NSMenuItem alloc]initWithTitle:titles[k] action:commands[k] keyEquivalent:@""];
   action.target=actions;
   action.tag=j;
   if(k==0&&[[catalog[j][@"path"] lastPathComponent] isEqual:@"pixelwake"])action.enabled=NO;
   [context addItem:action];
  }
  tab.menu=context;
  NSButton *x=[NSButton buttonWithTitle:@"×" target:actions action:@selector(removeToy:)];x.tag=j;x.bordered=NO;x.font=[NSFont systemFontOfSize:14 weight:NSFontWeightMedium];x.toolTip=[@"Remove " stringByAppendingString:label];[x.widthAnchor constraintEqualToConstant:22].active=YES;[group addArrangedSubview:x];}[strip addArrangedSubview:group];}
 NSButton *plus=[NSButton buttonWithTitle:@"+" target:actions action:@selector(browse:)];plus.toolTip=@"Add terminal executable";plus.font=[NSFont systemFontOfSize:18 weight:NSFontWeightMedium];[strip addArrangedSubview:plus];
 NSSize stripSize=strip.fittingSize;strip.frame=NSMakeRect(0,0,MAX(stripSize.width,1),MAX(stripSize.height,32));bar.documentView=strip;
 NSInteger active=preferredTab>=0&&preferredTab<(NSInteger)catalog.count?preferredTab:(NSInteger)catalog.count;for(NSButton *tab in actions.tabButtons)if(tab.tag==active){[actions selectToy:tab];[strip scrollRectToVisible:tab.superview.frame];break;}

 NSArray *labels=editing?@[@"Cancel",@"Done"]:@[@"Quit",@"Launch session"];SEL selectors[]={@selector(quit:),@selector(launch:)};for(int i=0;i<2;i++){NSButton *button=[NSButton buttonWithTitle:labels[i] target:actions action:selectors[i]];button.frame=NSMakeRect(i==0?24:635,22,i==1?160:140,34);if(i==1)button.keyEquivalent=@"\r";[root addSubview:button];}
 deck.contentView=root;
 [deck makeKeyAndOrderFront:nil];
 [NSApp activateIgnoringOtherApps:YES];
 NSModalResponse result=[NSApp runModalForWindow:deck];
 if(result==NSAlertThirdButtonReturn){[deck orderOut:nil];return NO;}
 for(NSUInteger i=0;i<catalog.count;i++){ToyOptions *o=options[i];
 NSDictionary *updated=serializeToy(catalog[i],o);
 NSDictionary *initial=formDefaults[i];
 if(![updated[@"path"] isEqual:initial[@"path"]])preferredTab=i;
 if(![updated isEqual:initial]){
  NSMutableDictionary *entry=[catalog[i] mutableCopy];
  for(NSString *key in updated)
   if(![updated[key] isEqual:initial[key]])entry[key]=updated[key];
  if(![updated[@"flags"] isEqual:initial[@"flags"]])[entry removeObjectForKey:@"args"];
  catalog[i]=entry;
 }
 }
 aspectIndex=ratioMenu.indexOfSelectedItem;
 rateIndex=rateMenu.indexOfSelectedItem;
 previewIndex=previewMenu.indexOfSelectedItem;
 scaleIndex=scaleMenu.indexOfSelectedItem;
 draftPosition=xy.state==NSControlStateValueOn;
 draftPerformance=perf.indexOfSelectedItem;draftSmooth=filter.state==NSControlStateValueOn;draftResolution=res.doubleValue;draftScenic=sc.state==NSControlStateValueOn;draftCarnival=cm.state==NSControlStateValueOn;draftRandom=ra.state==NSControlStateValueOn;draftJitter=ji.state==NSControlStateValueOn;draftInterval=MAX(1,MIN(86400,iv.doubleValue));draftVariation=MAX(0,MIN(86400,va.doubleValue));
 if(result==DeckReloadApplet)continue;
 if(result==DeckCloseApplet||result==DeckDuplicateApplet||result==DeckResetApplet){
  NSInteger idx=actions.appletIndex;
  if(idx<0||idx>=(NSInteger)catalog.count)continue;
  NSDictionary *item=catalog[idx];
  if(result==DeckCloseApplet){
   [catalog removeObjectAtIndex:idx];
   preferredTab=MIN(idx,(NSInteger)catalog.count-1);
  }else if(result==DeckDuplicateApplet){
   if([[item[@"path"] lastPathComponent] isEqual:@"pixelwake"])continue;
   NSMutableDictionary *copy=[item mutableCopy];
   copy[AppletIDKey]=NSUUID.UUID.UUIDString;
   NSUInteger enabled=0;
   for(NSDictionary *entry in catalog)if([entry[@"enabled"] boolValue])enabled++;
   if(enabled>=MaxPanes)copy[@"enabled"]=@NO;
   [catalog insertObject:copy atIndex:idx+1];
   preferredTab=idx+1;
  }else{
   NSMutableDictionary *defaults=[@{@"path":item[@"path"], AppletIDKey:item[AppletIDKey],
                                    @"enabled":item[@"enabled"]?:@NO} mutableCopy];
   catalog[idx]=defaults;
   preferredTab=idx;
  }
  continue;
 }
 if(result==NSAlertSecondButtonReturn){preferredTab=[tabs indexOfTabViewItem:tabs.selectedTabViewItem];NSAlert *add=[NSAlert new];add.messageText=@"Add terminal program";add.informativeText=@"Select an arm64 terminal-based binary. Enter an executable name from PATH or browse for a file. Arguments are passed directly, not through a shell.";NSView *form=[[NSView alloc]initWithFrame:NSMakeRect(0,0,470,recent.count?147:108)];NSTextField *binary=field(@""),*flags=field(@"");binary.placeholderString=@"vm_stat, dmesg, cava…";flags.placeholderString=@"Optional command line flags";NSTextField *bl=[NSTextField labelWithString:@"Executable name or path"],*fl=[NSTextField labelWithString:@"Optional command line flags"];bl.frame=NSMakeRect(0,86,470,18);binary.frame=NSMakeRect(0,57,470,26);fl.frame=NSMakeRect(0,34,470,18);flags.frame=NSMakeRect(0,4,470,26);for(NSView *v in @[bl,binary,fl,flags])[form addSubview:v];
 if(recent.count){
  actions.binaryField=binary;
  [form addSubview:recentPicker(recent,NSMakeRect(0,113,470,26),actions)];
 }
 add.accessoryView=form;[add addButtonWithTitle:@"Add"];[add addButtonWithTitle:@"Browse…"];[add addButtonWithTitle:@"Cancel"];NSInteger response=[add runModal];NSMutableArray *paths=[NSMutableArray new];if(response==NSAlertFirstButtonReturn){NSString *path=resolveBinary(binary.stringValue);if(path)[paths addObject:path];else{NSAlert *e=[NSAlert new];e.messageText=@"Executable not found";e.informativeText=binary.stringValue;[e runModal];}}else if(response==NSAlertSecondButtonReturn){NSOpenPanel *p=[NSOpenPanel openPanel];p.canChooseFiles=YES;p.canChooseDirectories=NO;p.allowsMultipleSelection=YES;p.message=@"Select an arm64 terminal-based binary.";
 if(recent.count){
  actions.binaryPanel=p;
  NSView *accessory=[[NSView alloc]initWithFrame:NSMakeRect(0,0,460,40)];
  [accessory addSubview:recentPicker(recent,NSMakeRect(12,6,436,26),actions)];
  p.accessoryView=accessory;
  p.accessoryViewDisclosed=YES;
 }
 if([p runModal]==NSModalResponseOK)for(NSURL *u in p.URLs){NSString *path=resolveBinary(u.path);if(path)[paths addObject:path];}
 actions.binaryPanel=nil;
 }
 NSInteger first=-1;
 for(NSString *path in paths){
  NSUInteger existing=[catalog indexOfObjectPassingTest:^BOOL(NSDictionary *item,NSUInteger index,BOOL *stop){
   return [[item[@"path"] stringByStandardizingPath] isEqual:path];
  }];
  if(existing!=NSNotFound){if(first<0)first=(NSInteger)existing;continue;}
  if(first<0)first=(NSInteger)catalog.count;
  [catalog addObject:@{@"path":path,AppletIDKey:NSUUID.UUID.UUIDString,@"enabled":@YES,@"flags":flags.stringValue}];
  [recent removeObject:path];
  [recent insertObject:path atIndex:0];
  if(recent.count>10)[recent removeLastObject];
 }
 if(first>=0)preferredTab=first;
 continue;
 }

 NSUInteger count=0;NSString *problem=nil;
 for(NSUInteger index=0;index<catalog.count;index++){
  NSDictionary *item=catalog[index];if(![item[@"enabled"] boolValue])continue;
  count++;
  NSString *error=configurationError(item);
  if(error){preferredTab=index;problem=[NSString stringWithFormat:@"%@: %@",[item[@"path"] lastPathComponent],error];break;}
 }
 if(!problem&&(editing||count>=1)&&count<=MaxPanes)break;NSAlert *err=[NSAlert new];err.messageText=@"Check launch configuration";err.informativeText=problem?:@"Select 1–8 executable toys.";[err runModal];}}
 NSMutableArray *chosen=[NSMutableArray new];for(NSDictionary *item in catalog)if([item[@"enabled"] boolValue]){NSString *error=configurationError(item);if(error){NSLog(@"Invalid configuration %@: %@",item[@"path"],error);return NO;}[chosen addObject:item];}if((!editing&&!chosen.count)||chosen.count>MaxPanes){[deck orderOut:nil];return NO;}draftScenic=draftScenic&&hasRC2(chosen);
 NSMutableArray *savedCatalog=[NSMutableArray new];
 for(NSDictionary *entry in catalog){
  NSMutableDictionary *saved=[entry mutableCopy];
  [saved removeObjectsForKeys:@[@"_helpOptions",@"_timelineOptions"]];
  [savedCatalog addObject:saved];
 }
 NSDictionary *out=@{@"outputAspect":@(aspectIndex),@"syphonRate":@(rateIndex),@"syphonScale":@(scaleIndex),@"previewDivisor":@(previewIndex+1),
 @"split":@(split?:[cfg[@"split"] intValue]),@"left":@(left?:[cfg[@"left"] intValue]),
 @"positionKeys":@(draftScenic&&draftPosition),@"toys":savedCatalog,@"recentApplets":recent,@"scenic":@(draftScenic),@"randomize":@(draftRandom),@"jitter":@(draftJitter),@"carnivalMode":@(draftCarnival),@"interval":@(draftInterval),@"variation":@(draftVariation),@"resolution":@(draftResolution),@"performance":@(draftPerformance),@"smooth":@(draftSmooth)};if(editing){if([out isEqual:cfg]&&[out isEqual:activeConfiguration]){[deck orderOut:nil];return NO;}NSAlert *decision=[NSAlert new];decision.messageText=@"Settings changed";decision.informativeText=@"Apply the changes to this session or save them for the next launch?";[decision addButtonWithTitle:@"Apply Now"];[decision addButtonWithTitle:@"Save only"];[decision addButtonWithTitle:@"Discard"];NSInteger choice=[decision runModal];if(choice==NSAlertThirdButtonReturn){[deck orderOut:nil];return NO;}applyRequested=choice==NSAlertFirstButtonReturn;}
 NSError *saveError=nil;
 if(!resumeSession&&!saveConfigIfCurrent(out,nil,&saveError)){
  NSLog(@"Configuration save failed: %@",saveError);
  applyRequested=NO;
  NSAlert *alert=[NSAlert new];
  alert.messageText=@"Configuration save failed";
  alert.informativeText=saveError.localizedDescription?:@"The settings could not be written.";
  [alert runModal];
  [deck orderOut:nil];
  return NO;
 }
 [deck orderOut:nil];
 exitBaseline=resumeSession?savedConfiguration:out;
 saveOnlyPending=editing&&!applyRequested;
 if(editing){pendingConfiguration=out;pendingItems=[catalog copy];}
 else{selected=chosen;activeConfiguration=out;[self readSessionSettings:out];}
 return YES;
}

-(NSMenuItem *)menuItem:(NSString *)title action:(SEL)action key:(NSString *)key {
 NSMenuItem *item=[[NSMenuItem alloc]initWithTitle:title action:action keyEquivalent:key];
 item.target=self;
 return item;
}

-(void)showAbout:(id)sender {
 if(!aboutPanel)aboutPanel=[MetallityAboutPanel new];
 [aboutPanel makeKeyAndOrderFront:nil];
}

-(void)installMenu {
 NSMenu *bar=[NSMenu new];
 NSMenuItem *app=[NSMenuItem new];
 [bar addItem:app];
 NSMenu *menu=[[NSMenu alloc]initWithTitle:@"Metallity"];
 app.submenu=menu;
 [menu addItem:[self menuItem:@"About Metallity" action:@selector(showAbout:) key:@""]];
 [menu addItem:NSMenuItem.separatorItem];
 [menu addItem:[self menuItem:@"Settings…" action:@selector(openSettings:) key:@","]];
 [menu addItem:[self menuItem:@"Return to Control Deck" action:@selector(showControlDeck:) key:@""]];
 [menu addItem:[self menuItem:@"Restart All Applets" action:@selector(restartAll:) key:@"r"]];
 [menu addItem:[self menuItem:@"Rearrange Panes" action:@selector(rearrange:) key:@""]];
 [menu addItem:NSMenuItem.separatorItem];
 [menu addItem:[self menuItem:@"Quit Metallity" action:@selector(quitApp:) key:@"q"]];

 NSMenuItem *viewMenuItem=[NSMenuItem new];
 NSMenu *viewMenu=[[NSMenu alloc]initWithTitle:@"View"];
 viewMenuItem.submenu=viewMenu;
 [bar addItem:viewMenuItem];
 NSMenuItem *fullScreen=[self menuItem:@"Enter Full Screen" action:@selector(toggleSessionFullScreen:) key:@"f"];
 fullScreen.keyEquivalentModifierMask=NSEventModifierFlagControl|NSEventModifierFlagCommand;
 [viewMenu addItem:fullScreen];

 appletsMenuItem=[NSMenuItem new];
 [bar addItem:appletsMenuItem];
 appletsMenu=[[NSMenu alloc]initWithTitle:@"Applets"];
 appletsMenuItem.submenu=appletsMenu;
 appletsMenuItem.hidden=YES;
 NSMenu *help=[[NSMenu alloc]initWithTitle:@"Help"];
 NSMenuItem *helpItem=[NSMenuItem new];
 [bar addItem:helpItem];
 helpItem.submenu=help;
 [help addItem:[self menuItem:@"About Metallity" action:@selector(showAbout:) key:@""]];
 NSApp.mainMenu=bar;
 NSApp.helpMenu=help;
}

-(AppletTimelineState *)timelineState {
 return timelineTerm?[timelines objectForKey:timelineTerm]:nil;
}

-(BOOL)timelineIsPlaying {
 return [self timelineState].playing;
}

-(NSDictionary *)timelineParameter {
 return timelineView.parameter.selectedItem.representedObject;
}

-(NSUInteger)timelineKeyIndex:(NSString *)parameter at:(double)time state:(AppletTimelineState *)state {
 return [state.keys indexOfObjectPassingTest:^BOOL(NSDictionary *key,NSUInteger index,BOOL *stop){
  return [key[@"parameter"] isEqual:parameter]&&[key[@"time"] doubleValue]==time;
 }];
}

-(void)refreshTimeline {
 AppletTimelineState *state=[self timelineState];
 if(!state||!timelineView)return;
 NSDictionary *option=[self timelineParameter];
 timelineView.track.keys=state.keys;
 timelineView.track.parameter=option[@"name"];
 timelineView.track.head=state.head;
 [timelineView.track setNeedsDisplay:YES];
 timelineView.time.stringValue=[NSString stringWithFormat:@"%.1f s",state.head];
 timelineView.play.title=state.playing?@"Stop":@"Play";
 timelineView.play.enabled=timelineTerm->fd>=0&&(state.playing||state.keys.count>0);
 timelineView.parameter.enabled=!state.playing;
 timelineView.value.enabled=!state.playing;
 timelineView.readout.enabled=!state.playing;
 if(liveTerm==timelineTerm)[self updateLiveAvailability];
 timelineView.key.enabled=!state.playing;
 timelineView.arrival.enabled=!state.playing;
 timelineView.remove.enabled=!state.playing&&
    [self timelineKeyIndex:option[@"name"] at:state.head state:state]!=NSNotFound;
}

// Only explicit edits write markers. Seeking and playback are read-only.
-(void)editMarker:(NSNumber *)value parameter:(NSString *)name state:(AppletTimelineState *)state {
 NSUInteger i=[self timelineKeyIndex:name at:state.head state:state];
 if(i==NSNotFound)return;
 NSMutableDictionary *marker=[state.keys[i] mutableCopy];
 marker[@"value"]=value;
 state.keys[i]=[marker copy];
}

-(void)syncTimelineValue {
 AppletTimelineState *state=[self timelineState];
 NSDictionary *option=[self timelineParameter];
 NSString *parameter=option[@"name"];
 if(!state||!parameter)return;
 double start=0,value=[(state.origin[parameter]?:option[@"default"]) doubleValue];
 BOOL marked=NO;
 for(NSDictionary *key in state.keys){
  if(![key[@"parameter"] isEqual:parameter])continue;
  marked=YES;
  double end=[key[@"time"] doubleValue];
  value=markerSample(state.head,start,value,end,[key[@"value"] doubleValue],[key[@"arrival"] boolValue]);
  if(end>=state.head)break;
  start=end;
 }
 if(!marked)value=[(state.draft[parameter]?:option[@"default"]) doubleValue];
 value=appletSliderValue(option,value);
 timelineView.value.minValue=[option[@"minimum"] doubleValue];
 timelineView.value.maxValue=[option[@"maximum"] doubleValue];
 timelineView.value.doubleValue=value;
 timelineView.readout.stringValue=appletSliderString(option,value);
 if(marked){
  if(!timelineTerm.liveValues)timelineTerm.liveValues=[NSMutableDictionary new];
  timelineTerm.liveValues[parameter]=@(value);
  if(liveTerm==timelineTerm&&[liveControl.option[@"name"] isEqual:parameter])
   liveControl.fixed.value=value;
  if(!state.playing&&timelineTerm->fd>=0&&state.output.length<8192)
   [self queueTimelineValue:@(value) parameter:parameter state:state];
 }
 [self refreshTimeline];
}

-(void)timelineParameterChanged:(id)sender {
 [self syncTimelineValue];
}

-(AppletTimelineState *)ensureTimelineForIndex:(NSUInteger)i {
 Term *term=terms[i];
 if(!timelines)timelines=[NSMapTable weakToStrongObjectsMapTable];
 AppletTimelineState *state=[timelines objectForKey:term];
 if(!state){
  state=[AppletTimelineState new];
  NSArray *options=timelineOptions(selected[i]);
  for(NSDictionary *option in options){
   NSString *parameter=option[@"name"];
   id saved=savedParameter(selected[i],option);
   state.draft[parameter]=@(clampOption(option,[(saved?:option[@"default"]) doubleValue]));
   NSUInteger arg=[term->command indexOfObject:longFlag(parameter)];
   if(arg!=NSNotFound&&arg+1<term->command.count)
    state.draft[parameter]=@(clampOption(option,[term->command[arg+1] doubleValue]));
  }
  for(NSString *name in state.draft.allKeys)
   if(term.liveValues[name])state.draft[name]=term.liveValues[name];
  state.origin=[state.draft copy];
  [timelines setObject:state forKey:term];
 }
 state.generation=term->generation;
 return state;
}

-(void)openTimeline:(NSMenuItem *)sender {
 if(editing||!window)return;
 Term *term=sender.representedObject;
 NSUInteger i=[terms indexOfObjectIdenticalTo:term];
 if(i>=terms.count)return;
 NSArray *options=timelineOptions(selected[i]);
 if(!options.count)return;
 if(timelineTerm==term&&timelineView)return;
 [self detachTimeline];
 timelineTerm=term;
 [self ensureTimelineForIndex:i];
 timelineView=[[AppletTimelineView alloc]initWithFrame:NSZeroRect];
 timelineView.translatesAutoresizingMaskIntoConstraints=NO;
 for(NSDictionary *option in options){
  if(!positionKeys&&positionAxis(option[@"name"]))continue;
  [timelineView.parameter addItemWithTitle:option[@"label"]];
  [timelineView.parameter itemAtIndex:timelineView.parameter.numberOfItems-1].representedObject=option;
 }
 [timelineView.parameter selectItemAtIndex:0];
 timelineView.parameter.target=self;
 timelineView.parameter.action=@selector(timelineParameterChanged:);
 timelineView.value.target=self;
 timelineView.value.action=@selector(previewTimelineValue:);
 timelineView.readout.target=self;
 timelineView.readout.action=@selector(timelineReadoutChanged:);
 timelineView.value.continuous=YES;
 timelineView.play.target=self;
 timelineView.play.action=@selector(toggleTimelinePlayback:);
 timelineView.key.target=self;
 timelineView.key.action=@selector(setTimelineKey:);
 timelineView.arrival.target=self;
 timelineView.arrival.action=@selector(setTimelineKey:);
 timelineView.remove.target=self;
 timelineView.remove.action=@selector(removeTimelineKey:);
 timelineView.close.target=self;
 timelineView.close.action=@selector(closeTimeline:);
 __weak Host *weakHost=self;
 timelineView.track.seek=^(double seconds,NSString *lane){
  Host *host=weakHost;
  AppletTimelineState *timeline=[host timelineState];
  if(!timeline||timeline.playing)return;
  if(![host->window makeFirstResponder:nil])return;
  if(lane){
   NSPopUpButton *menu=host->timelineView.parameter;
   for(NSMenuItem *item in menu.itemArray)
    if([item.representedObject[@"name"] isEqual:lane]){[menu selectItem:item];break;}
  }
  timeline.head=seconds;
  [host syncTimelineValue];
 };
 NSView *root=window.contentView;
 [root addSubview:timelineView];
 [NSLayoutConstraint activateConstraints:@[
  [timelineView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
  [timelineView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
  [timelineView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
  [timelineView.heightAnchor constraintEqualToConstant:TimelineHeight]
 ]];
 [self layoutLiveBar];
 [self syncTimelineValue];
}

-(void)stopTimeline:(AppletTimelineState *)state {
 if(!state.playing)return;
 state.playing=NO;
 [self updateLiveAvailability];
 if(state.hasArrivals)
  [state.output appendData:[@"ramp-stop\n" dataUsingEncoding:NSUTF8StringEncoding]];
}

-(void)closeTimeline:(id)sender {
 [self detachTimeline];
 [self layoutLiveBar];
}

-(void)detachTimeline {
 [self stopTimeline:[self timelineState]];
 [timelineView removeFromSuperview];
 timelineView=nil;
 timelineTerm=nil;
}

-(BOOL)timelineContainsEvent:(NSEvent *)event {
 if(!timelineView)return NO;
 NSPoint point=[timelineView convertPoint:event.locationInWindow fromView:nil];
 return NSPointInRect(point,timelineView.bounds);
}

-(void)queueTimelineValue:(NSNumber *)value parameter:(NSString *)parameter
                   state:(AppletTimelineState *)state {
 // Names come from timelineOptions and values from the bounded numeric control.
 NSString *command=[NSString stringWithFormat:@"set %@ %@\n",parameter,value.stringValue];
 [state.output appendData:[command dataUsingEncoding:NSUTF8StringEncoding]];
}

-(void)endReaction {
 Term *t=reactTerm;
 if(t&&[terms containsObject:t]&&t->fd>=0){
  AppletTimelineState *s=[timelines objectForKey:t];
  if(s&&!s.playing&&s.generation==t->generation&&lastToken)
   [self queueTimelineValue:@(reactBase) parameter:reactOption[@"name"] state:s];
 }
 if(reactOption&&reactSocket>=0)close(reactSocket);
 reactSocket=-1;reactTerm=nil;reactOption=nil;lastToken=nil;reactButton.title=@"React…";
 reactButton.toolTip=@"Select a live slider, then choose an audio band.";
}
-(void)chooseReaction {
 if(reactSocket>=0){[self endReaction];return;}
 Term *t=liveTerm;
 NSUInteger i=[terms indexOfObjectIdenticalTo:t];
 NSDictionary *o=liveControl.option;
 NSAlert *a=[NSAlert new];
 if(!t||i>=terms.count||t->fd<0||!liveControl.fixed||![timelineOptions(selected[i]) containsObject:o]){
  a.messageText=@"Choose a live numeric slider first.";
  a.informativeText=@"Try yaw on RC2 or Irisweave. The slider sets the value at silence.";
  [a runModal];return;
 }
 a.messageText=[NSString stringWithFormat:@"%@  /  %@",[self paneTitle:i],o[@"label"]?:o[@"name"]];
 double base=liveControl.fixed.value,lo=[o[@"minimum"] doubleValue],hi=[o[@"maximum"] doubleValue];
 a.informativeText=[NSString stringWithFormat:@"Quiet = %g. Choose a band and a loud value (%g to %g). Start the audio sender separately. Click Stop FX to disconnect.",base,lo,hi];
 NSView *box=[[NSView alloc]initWithFrame:NSMakeRect(0,0,300,34)];
 NSPopUpButton *band=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(0,2,170,28) pullsDown:NO];
 [band addItemsWithTitles:@[@"63 Hz · Bass",@"160 Hz",@"400 Hz",@"1 kHz",@"2.5 kHz",@"6.25 kHz",@"16 kHz"]];
 NSTextField *peak=[[NSTextField alloc]initWithFrame:NSMakeRect(180,4,115,24)];
 peak.stringValue=appletSliderString(o,base+(base>(lo+hi)/2?-.15:.15)*(hi-lo));
 [box addSubview:band];[box addSubview:peak];a.accessoryView=box;
 [a addButtonWithTitle:@"Connect"];[a addButtonWithTitle:@"Cancel"];
 if([a runModal]!=NSAlertFirstButtonReturn)return;
 double end=0;
 NSScanner *scan=[NSScanner scannerWithString:peak.stringValue];
 if(![scan scanDouble:&end]||!scan.isAtEnd||!isfinite(end)||end<lo||end>hi){
  NSAlert *err=[NSAlert new];err.messageText=@"Enter a number within the slider range.";[err runModal];return;
 }
 int fd=socket(AF_INET,SOCK_DGRAM,0);
 struct sockaddr_in addr={.sin_family=AF_INET,.sin_port=htons(47907),.sin_addr={.s_addr=htonl(INADDR_LOOPBACK)}};
 if(fd<0||fcntl(fd,F_SETFD,FD_CLOEXEC)<0||fcntl(fd,F_SETFL,O_NONBLOCK)<0||
    bind(fd,(struct sockaddr *)&addr,sizeof addr)<0){
  if(fd>=0)close(fd);
  NSAlert *err=[NSAlert new];err.messageText=@"Could not open local UDP port 47907.";[err runModal];return;
 }
 [self ensureTimelineForIndex:i];
 reactSocket=fd;reactTerm=t;reactOption=o;reactBase=base;reactPeak=end;
 reactBand=(int)band.indexOfSelectedItem;lastSound=nextSound=level=0;
 reactButton.title=@"Stop FX";
 reactButton.toolTip=[NSString stringWithFormat:@"%@ · %@ → %@ (waiting for audio)",[self paneTitle:i],band.titleOfSelectedItem,o[@"name"]];
}
-(void)reactAt:(double)now {
 if(reactSocket<0||now<nextSound)return;
 nextSound=now+1./60;
 Term *t=reactTerm;
 NSUInteger i=[terms indexOfObjectIdenticalTo:t];
 if(!t||i>=terms.count||![timelineOptions(selected[i]) containsObject:reactOption]){[self endReaction];return;}
 unsigned char packet[12];
 for(int j=0;j<64;j++){
  ssize_t n=recv(reactSocket,packet,sizeof packet,0);
  if(n<0)break;
  if(n!=11||memcmp(packet,"THB1",4))continue;
  lastSound=now;level=packet[4+reactBand]/255.;
 }
 int active;
 double v=soundValue(reactBase,reactPeak,level,lastSound,now,&active);
 NSString *title=active?@"Stop FX ●":@"Stop FX";
 if(![reactButton.title isEqual:title])reactButton.title=title;
 AppletTimelineState *s=[timelines objectForKey:t];
 if(!s||s.playing||t->fd<0||s.generation!=t->generation){
  lastToken=nil;return;
 }
 if(editing||s.output.length||(!active&&!lastToken))return;
 NSString *token=appletSliderString(reactOption,v);
 if(![token isEqual:lastToken])
  [self queueTimelineValue:@(token.doubleValue) parameter:reactOption[@"name"] state:s];
 lastToken=active?token:nil;
}

-(void)queueArrival:(NSDictionary *)key from:(NSString *)from duration:(double)duration
                 state:(AppletTimelineState *)state {
 NSString *command=[NSString stringWithFormat:@"ramp %@ %@ %@ %@\n",key[@"parameter"],from,
                    [key[@"value"] stringValue],[@(duration) stringValue]];
 [state.output appendData:[command dataUsingEncoding:NSUTF8StringEncoding]];
}

-(void)queueTimelineKey:(NSUInteger)index state:(AppletTimelineState *)state {
 NSDictionary *key=state.keys[index];
 NSString *parameter=key[@"parameter"];
 for(NSUInteger i=index+1;i<state.keys.count;i++){
  NSDictionary *next=state.keys[i];
  if(![next[@"parameter"] isEqual:parameter])continue;
  double remaining=[next[@"time"] doubleValue]-state.head;
  if([next[@"arrival"] boolValue]&&remaining>0){
   [self queueArrival:next from:[key[@"value"] stringValue] duration:remaining state:state];
   return;
  }
  break;
 }
 if([key[@"arrival"] boolValue])
  [self queueArrival:key from:[key[@"value"] stringValue] duration:0 state:state];
 else
  [self queueTimelineValue:key[@"value"] parameter:parameter state:state];
}

-(void)timelineReadoutChanged:(NSTextField *)field {
 NSDictionary *option=[self timelineParameter];
 NSScanner *scanner=[NSScanner scannerWithString:field.stringValue];
 scanner.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
 double value;
 if(![scanner scanDouble:&value]||!scanner.isAtEnd||!isfinite(value)){
  [self syncTimelineValue];
  return;
 }
 timelineView.value.doubleValue=appletSliderValue(option,value);
 [self previewTimelineValue:timelineView.value];
}

-(void)previewTimelineValue:(NSSlider *)sender {
 AppletTimelineState *state=[self timelineState];
 if(!state||state.playing)return;
 NSDictionary *option=[self timelineParameter];
 NSString *parameter=option[@"name"];
 NSNumber *value=@(appletSliderValue(option,sender.doubleValue));
 sender.doubleValue=value.doubleValue;
 timelineView.readout.stringValue=appletSliderString(option,value.doubleValue);
 [self editMarker:value parameter:parameter state:state];
 state.draft[parameter]=value;
 if(!timelineTerm.liveValues)timelineTerm.liveValues=[NSMutableDictionary new];
 timelineTerm.liveValues[parameter]=value;
 if(!timelineTerm.sessionValues)timelineTerm.sessionValues=[NSMutableDictionary new];
 timelineTerm.sessionValues[parameter]=value;
 if(liveTerm==timelineTerm&&[liveControl.option[@"name"] isEqual:parameter])
  liveControl.fixed.value=value.doubleValue;
 if(timelineTerm->fd>=0&&state.output.length<4096)
  [self queueTimelineValue:value parameter:parameter state:state];
}

-(void)setTimelineKey:(id)sender {
 AppletTimelineState *state=[self timelineState];
 if(!state||state.playing)return;
 NSString *parameter=[self timelineParameter][@"name"];
 NSUInteger index=[self timelineKeyIndex:parameter at:state.head state:state];
 NSDictionary *key=@{@"parameter":parameter,@"time":@(state.head),
                     @"value":@(appletSliderValue([self timelineParameter],timelineView.value.doubleValue)),
                     @"arrival":@(sender==timelineView.arrival)};
 if(index!=NSNotFound)state.keys[index]=key;
 else{
  if(state.keys.count>=256){NSBeep();return;}
  [state.keys addObject:key];
  [state.keys sortUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){
   NSComparisonResult order=[a[@"time"] compare:b[@"time"]];
   return order==NSOrderedSame?[a[@"parameter"] compare:b[@"parameter"]]:order;
  }];
 }
 [self refreshTimeline];
}

-(void)removeTimelineKey:(id)sender {
 AppletTimelineState *state=[self timelineState];
 if(!state||state.playing)return;
 NSUInteger index=[self timelineKeyIndex:[self timelineParameter][@"name"] at:state.head state:state];
 if(index!=NSNotFound){
  NSString *name=state.keys[index][@"parameter"];
  state.draft[name]=state.keys[index][@"value"];
  [state.keys removeObjectAtIndex:index];
 }
 [self syncTimelineValue];
}

-(void)toggleTimelinePlayback:(id)sender {
 AppletTimelineState *state=[self timelineState];
 if(!state)return;
 if(state.playing){
  [self stopTimeline:state];
 }else{
  if(!state.keys.count||timelineTerm->fd<0)return;
  state.head=0;
  state.started=nowSeconds();
  state.nextKey=0;
  state.nextDisplay=0;
  state.playing=YES;
  state.hasArrivals=NO;
  NSMutableSet *seen=[NSMutableSet new];
  for(NSDictionary *key in state.keys){
   NSString *parameter=key[@"parameter"];
   NSNumber *origin=state.origin[parameter];
   if(![seen containsObject:parameter]&&origin&&[key[@"time"] doubleValue]>0)
    [self queueTimelineValue:origin parameter:parameter state:state];
   if([key[@"arrival"] boolValue]){
    state.hasArrivals=YES;
    double time=[key[@"time"] doubleValue];
    if(time>0&&![seen containsObject:parameter])
     [self queueArrival:key from:(origin.stringValue?:@"current") duration:time state:state];
   }
   [seen addObject:parameter];
  }
 }
 [self syncTimelineValue];
}

-(void)tickTimeline:(Term *)term now:(double)now {
 AppletTimelineState *state=[timelines objectForKey:term];
 if(!state)return;
 if(state.generation!=term->generation||term->fd<0){
  BOOL changed=state.generation!=term->generation||state.playing;
  state.generation=term->generation;
  state.playing=NO;
  [state.output setLength:0];
  state.writeOffset=0;
  if(changed&&term==timelineTerm)[self refreshTimeline];
  return;
 }
 if(state.playing){
  state.head=timelinePlayhead(now,state.started,[state.keys.lastObject[@"time"] doubleValue]);
  while(state.nextKey<state.keys.count){
   NSDictionary *key=state.keys[state.nextKey];
   if([key[@"time"] doubleValue]>state.head)break;
   if(!term.liveValues)term.liveValues=[NSMutableDictionary new];
   term.liveValues[key[@"parameter"]]=key[@"value"];
   if(term==liveTerm&&[liveControl.option[@"name"] isEqual:key[@"parameter"]])
    liveControl.fixed.value=[key[@"value"] doubleValue];
   [self queueTimelineKey:state.nextKey state:state];
   state.nextKey++;
  }
 }
 size_t offset=state.writeOffset;
 int result=timelineWrite(term->fd,state.output.bytes,state.output.length,&offset);
 state.writeOffset=offset;
 if(result<0){
  state.playing=NO;
  if(term==timelineTerm){NSBeep();[self refreshTimeline];}
 }
 if(result!=0){
  [state.output setLength:0];
  state.writeOffset=0;
  if(state.playing&&state.nextKey==state.keys.count){
   state.playing=NO;
   if(term==timelineTerm)[self syncTimelineValue];
  }
 }
 if(state.playing&&term==timelineTerm&&now>=state.nextDisplay){
  state.nextDisplay=now+1.0/30.0;
  [self syncTimelineValue];
 }
}

-(void)addPaneActions:(NSMenu *)menu term:(Term *)term {
 NSMenuItem *restart=[self menuItem:@"Restart Applet" action:@selector(restartPane:) key:@""];
 restart.representedObject=term;
 [menu addItem:restart];
 NSMenuItem *duplicate=[self menuItem:@"Duplicate Pane" action:@selector(duplicatePane:) key:@""];
 duplicate.representedObject=term;
 [menu addItem:duplicate];
 NSMenuItem *settings=[self menuItem:@"Settings" action:@selector(openPaneSettings:) key:@""];
 settings.representedObject=term;
 [menu addItem:settings];
 NSUInteger index=[terms indexOfObjectIdenticalTo:term];
 if(index<selected.count&&timelineOptions(selected[index]).count){
  NSMenuItem *timeline=[self menuItem:@"Timeline…" action:@selector(openTimeline:) key:@""];
  timeline.representedObject=term;
  [menu addItem:timeline];
 }
 NSMenuItem *close=[self menuItem:term->liveCopy?@"Close Duplicate":@"Close Pane" action:@selector(closePane:) key:@""];
 close.representedObject=term;
 [menu addItem:close];
}

-(NSString *)paneTitle:(NSUInteger)i {
 NSDictionary *item=selected[i];
 NSString *name=[item[@"path"] lastPathComponent];
 NSString *role=item[@"role"];
 return role.length?[NSString stringWithFormat:@"%lu. %@ (%@)",(unsigned long)i+1,name,role]
                   :[NSString stringWithFormat:@"%lu. %@",(unsigned long)i+1,name];
}

-(void)updateLiveAvailability {
 Term *term=liveTerm;
 NSUInteger index=[terms indexOfObjectIdenticalTo:term];
 BOOL enabled=term&&index<selected.count&&(!timelineOptions(selected[index]).count||
               (term->fd>=0&&![timelines objectForKey:term].playing));
 liveControl.fixed.slider.enabled=enabled&&liveControl.fixed.slider.minValue<liveControl.fixed.slider.maxValue;
 liveControl.fixed.field.enabled=enabled;
 liveControl.checkbox.enabled=enabled;
 liveControl.choiceMenu.enabled=enabled;
}

-(void)openSelectedPaneSettings:(id)sender {
 if(!liveTerm)return;
 NSMenuItem *item=[NSMenuItem new];
 item.representedObject=liveTerm;
 [self openPaneSettings:item];
}

-(void)applyPaneOption:(NSButton *)sender {
 Term *term=liveTerm;
 if(!term||editing||![sender isDescendantOf:liveEditor])return;
 NSUInteger i=[terms indexOfObjectIdenticalTo:term];
 if(i>=selected.count||timelineOptions(selected[i]).count||!liveControl)return;
 if(![window makeFirstResponder:nil])return;
 id value=[liveControl readValue];
 if(!value)return;
 if(!term.sessionValues)term.sessionValues=[NSMutableDictionary new];
 term.sessionValues[liveControl.option[@"name"]]=value;
 [self launch:i];
}

-(void)sendLiveControl:(id)sender {
 Term *term=liveTerm;
 if(!term||term->fd<0||!liveControl)return;
 NSUInteger i=[terms indexOfObjectIdenticalTo:term];
 if(i>=terms.count||!timelineOptions(selected[i]).count)return;
 AppletTimelineState *state=[self ensureTimelineForIndex:i];
 if(state.playing||state.output.length>8192){NSBeep();[self showLiveParameter:nil];return;}
 NSString *name=liveControl.option[@"name"];
 id value=[liveControl readValue];
 if(term==reactTerm&&[name isEqual:reactOption[@"name"]])reactBase=[value doubleValue];
 NSString *token=liveControl.fixed?appletSliderString(liveControl.option,[value doubleValue]):
                 liveControl.checkbox?([value boolValue]?@"on":@"off"):value;
 if(!token.length||[token rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location!=NSNotFound)return;
 NSString *line=[NSString stringWithFormat:@"set %@ %@\n",name,token];
 [state.output appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
 if(!term.liveValues)term.liveValues=[NSMutableDictionary new];
 term.liveValues[name]=value;
 if(!term.sessionValues)term.sessionValues=[NSMutableDictionary new];
 term.sessionValues[name]=value;
 if(liveControl.fixed){
  state.draft[name]=value;
  if(term==timelineTerm&&[[self timelineParameter][@"name"] isEqual:name]){
   [self editMarker:value parameter:name state:state];
   timelineView.value.doubleValue=[value doubleValue];
   timelineView.readout.stringValue=token;
  }
 }
}

-(void)showLiveParameter:(id)sender {
 [liveEditor removeFromSuperview];
 liveEditor=nil;
 liveControl=nil;
 Term *term=liveTerm;
 NSDictionary *option=liveParameter.selectedItem.representedObject;
 NSUInteger index=[terms indexOfObjectIdenticalTo:term];
 if(!term||index>=selected.count)return;
 BOOL realtime=timelineOptions(selected[index]).count>0;
 if(!option){
  liveEditor=[NSButton buttonWithTitle:@"Open Settings…" target:self action:@selector(openSelectedPaneSettings:)];
 }else{
 NSString *name=option[@"name"];
 id value=term.liveValues[name];
 if(!value){
  NSUInteger arg=[term->command indexOfObject:longFlag(name)];
  if([option[@"control"] isEqual:@"CHECKBOX"])value=@(arg!=NSNotFound);
  else if(arg!=NSNotFound&&arg+1<term->command.count)value=term->command[arg+1];
  else value=option[@"default"];
 }
 NSDictionary *item=@{@"parameters":@{name:value?:@0}};
 liveControl=[[ParameterControl alloc]initWithOption:option item:item];
 if(liveControl.fixed){
  __weak Host *weak=self;
  if(realtime)liveControl.fixed.change=^{[weak sendLiveControl:nil];};
  if(liveControl.fixed.slider.hidden)liveEditor=liveControl.fixed.field;
  else {
   NSStackView *row=[NSStackView stackViewWithViews:@[liveControl.fixed.slider,liveControl.fixed.field]];
   row.orientation=NSUserInterfaceLayoutOrientationHorizontal;
   row.alignment=NSLayoutAttributeCenterY;
   liveEditor=row;
  }
 }else{
  NSControl *control=liveControl.checkbox?: (NSControl *)liveControl.choiceMenu;
  if(realtime){control.target=self;control.action=@selector(sendLiveControl:);}
  liveEditor=control;
 }
 if(!realtime){
  NSButton *apply=[NSButton buttonWithTitle:@"Apply & Restart" target:self action:@selector(applyPaneOption:)];
  apply.toolTip=@"Restart only this pane with the selected setting.";
  if(liveControl.choiceMenu)[liveControl.choiceMenu.widthAnchor constraintLessThanOrEqualToConstant:205].active=YES;
  NSStackView *group=[NSStackView stackViewWithViews:@[liveEditor,apply]];
  group.orientation=NSUserInterfaceLayoutOrientationHorizontal;
  group.alignment=NSLayoutAttributeCenterY;
  liveEditor=group;
 }
 }
 liveEditor.translatesAutoresizingMaskIntoConstraints=NO;
 [liveBar addSubview:liveEditor];
 editorLeft=[liveEditor.leadingAnchor constraintEqualToAnchor:liveBar.leadingAnchor constant:14];
 editorLeft.active=YES;
 [self layoutLiveBar];
 [liveEditor.centerYAnchor constraintEqualToAnchor:liveBar.bottomAnchor constant:-20].active=YES;
 [self updateLiveAvailability];
 if(realtime&&liveControl.choiceMenu)[liveEditor.widthAnchor constraintEqualToConstant:250].active=YES;
}

-(void)chooseLiveApplet:(id)sender {
 NSString *previous=liveParameter.selectedItem.representedObject[@"name"]?:@"yaw";
 liveTerm=liveApplet.selectedItem.representedObject;
 [liveParameter removeAllItems];
 NSUInteger i=[terms indexOfObjectIdenticalTo:liveTerm];
 if(i>=terms.count)return;
 for(NSDictionary *option in helpOptions(selected[i])){
  if(!positionKeys&&positionAxis(option[@"name"]))continue;
  NSString *kind=option[@"control"];
  if(![@[@"SLIDER",@"CHECKBOX",@"ANSISELECT",@"DROPDOWN"] containsObject:kind]||option[@"range"])continue;
  NSString *title=option[@"label"];
  if([kind isEqual:@"SLIDER"]&&[option[@"unit"] length])
   title=[NSString stringWithFormat:@"%@ (%@)",title,option[@"unit"]];
  [liveParameter addItemWithTitle:title];
  liveParameter.lastItem.representedObject=option;
  if([option[@"name"] isEqual:previous])[liveParameter selectItem:liveParameter.lastItem];
 }
 [liveParameter addItemWithTitle:@"Pane settings…"];
 [self showLiveParameter:nil];
}

-(void)layoutLiveBar {
 if(!window||!liveBar)return;
 NSRect bounds=window.contentView.bounds;
 BOOL narrow=NSWidth(bounds)<1000;
 CGFloat height=liveBar.hidden?0:(narrow?78:40);
 CGFloat timelineHeight=timelineView?TimelineHeight:0;
 paneBar.frame=NSMakeRect(0,timelineHeight,NSWidth(bounds),34);
 paneHint.frame=NSMakeRect(430,8,MAX(0,NSWidth(bounds)-440),18);
 paneHint.hidden=NSWidth(bounds)<760;
 timelineHeight+=34;
 liveBar.frame=NSMakeRect(0,timelineHeight,NSWidth(bounds),height);
 liveApplet.frame=NSMakeRect(10,height-34,164,28);
 liveParameter.frame=NSMakeRect(180,height-34,282,28);
 editorLeft.constant=narrow?14:476;
 CGFloat bottom=timelineHeight+height;
 NSRect preview=NSMakeRect(0,bottom,NSWidth(bounds),MAX(1,NSHeight(bounds)-bottom));
 if(outputAspect){
  NSArray *parts=[aspectNames()[outputAspect] componentsSeparatedByString:@":"];
  CGFloat ratio=[parts[0] doubleValue]/[parts[1] doubleValue];
  CGFloat w=MIN(NSWidth(preview),NSHeight(preview)*ratio),h=w/ratio;
  preview=NSMakeRect(NSMidX(preview)-w/2,NSMidY(preview)-h/2,w,h);
 }
 if(!NSEqualRects(view.frame,preview))view.frame=preview;
 tileEditor.frame=preview;
}

-(void)windowDidResize:(NSNotification *)note {
 if(note.object==window)[self layoutLiveBar];
}

-(void)refreshLiveBar {
 if(!window)return;
 NSView *root=window.contentView;
 if(!liveBar){
  liveBar=[[NSView alloc]initWithFrame:NSMakeRect(0,0,NSWidth(root.bounds),78)];
  liveBar.autoresizingMask=NSViewWidthSizable;
  [root addSubview:liveBar];
  liveApplet=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(10,40,164,28) pullsDown:NO];
  liveParameter=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(180,40,282,28) pullsDown:NO];
  liveApplet.target=self;
  liveApplet.action=@selector(chooseLiveApplet:);
  liveParameter.target=self;
  liveParameter.action=@selector(showLiveParameter:);
  [liveBar addSubview:liveApplet];
  [liveBar addSubview:liveParameter];
  [liveApplet setAccessibilityLabel:@"Applet pane"];
  [liveParameter setAccessibilityLabel:@"Applet parameter"];
 }
 [liveApplet removeAllItems];
 for(NSUInteger i=0;i<terms.count;i++){
  [liveApplet addItemWithTitle:[self paneTitle:i]];
  liveApplet.lastItem.representedObject=terms[i];
  if(terms[i]==liveTerm)[liveApplet selectItem:liveApplet.lastItem];
 }
 liveBar.hidden=liveApplet.numberOfItems==0;
 [self layoutLiveBar];
 if(liveBar.hidden){
  liveTerm=nil;
  liveControl=nil;
  [liveParameter removeAllItems];
  [liveEditor removeFromSuperview];
  liveEditor=nil;
 }else [self chooseLiveApplet:nil];
}


-(void)refreshAppletsMenu {
 [self refreshLiveBar];
 appletsMenuItem.hidden=!window||!terms.count;
 [appletsMenu removeAllItems];
 for(NSUInteger i=0;i<terms.count;i++){
  NSString *title=[self paneTitle:i];
  NSMenuItem *item=[[NSMenuItem alloc]initWithTitle:title action:NULL keyEquivalent:@""];
  item.submenu=[[NSMenu alloc]initWithTitle:title];
  [self addPaneActions:item.submenu term:terms[i]];
  [appletsMenu addItem:item];
 }
}

-(BOOL)showPaneMenu:(NSEvent *)event {
 if(editing||event.window!=window||[self timelineContainsEvent:event])return NO;
 NSPoint point=[view convertPoint:event.locationInWindow fromView:nil];
 if(!NSPointInRect(point,view.bounds))return NO;
 NSPoint cell=NSMakePoint(point.x*cols/view.bounds.size.width,
                           (view.isFlipped?point.y:view.bounds.size.height-point.y)*rows/view.bounds.size.height);
 for(NSUInteger i=0;i<terms.count;i++){
  if([self overlay:i]||!NSPointInRect(cell,rects[i]))continue;
  NSMenu *menu=[NSMenu new];
  [self addPaneActions:menu term:terms[i]];
  [NSMenu popUpContextMenu:menu withEvent:event forView:view];
  return YES;
 }
 return NO;
}

-(BOOL)canDuplicate:(NSUInteger)i {
 return !editing&&i<terms.count&&terms.count<MaxPanes&&
        ![[selected[i][@"path"] lastPathComponent] isEqual:@"pixelwake"]&&
        configurationError(selected[i])==nil;
}

-(BOOL)validateMenuItem:(NSMenuItem *)item {
 SEL action=item.action;
 if(action==@selector(quitApp:)||action==@selector(showAbout:))return YES;
 if(!window||editing||returningToMenu)return NO;
 if(action==@selector(toggleSessionFullScreen:)){
  item.title=(window.styleMask&NSWindowStyleMaskFullScreen)?@"Exit Full Screen":@"Enter Full Screen";
  return !fullScreenTransition&&window.isVisible&&!window.isMiniaturized;
 }
 if(action==@selector(duplicatePane:))return [self canDuplicate:[terms indexOfObjectIdenticalTo:item.representedObject]];
 if(action==@selector(restartPane:)||action==@selector(closePane:)||action==@selector(openPaneSettings:))
  return [terms indexOfObjectIdenticalTo:item.representedObject]!=NSNotFound;
 return YES;
}

-(void)restartPane:(NSMenuItem *)sender {
 NSUInteger i=[terms indexOfObjectIdenticalTo:sender.representedObject];
 if(!editing&&i<terms.count)[self launch:i];
}

-(void)duplicatePane:(NSMenuItem *)sender {
 NSUInteger i=[terms indexOfObjectIdenticalTo:sender.representedObject];
 if(![self canDuplicate:i])return;
 Term *copy=[[Term alloc]initWithName:terms[i]->name];
 copy->liveCopy=YES;
 selected=[selected arrayByAddingObject:selected[i]];
 terms=[terms arrayByAddingObject:copy];
 [self layout];
 [self launch:terms.count-1];
 [self refreshAppletsMenu];
}

-(void)closePane:(NSMenuItem *)sender {
 NSUInteger i=[terms indexOfObjectIdenticalTo:sender.representedObject];
 if(editing||i>=terms.count)return;
 if(!terms[i]->liveCopy)[closedAppletIDs addObject:selected[i][AppletIDKey]];
 if(mousePane==(NSInteger)i)mousePane=-1;
 else if(mousePane>(NSInteger)i)mousePane--;
 if(terms[i]==timelineTerm)[self closeTimeline:nil];
 [terms[i] stop];
 NSMutableArray *newTerms=[terms mutableCopy],*newSelected=[selected mutableCopy];
 [newTerms removeObjectAtIndex:i];
 [newSelected removeObjectAtIndex:i];
 terms=newTerms;
 selected=newSelected;
 [self layout];
 [self refreshAppletsMenu];
 [view draw];
}

-(void)showControlDeck:(id)sender {
 if(window&&!editing)[self returnToMenu];
}

-(void)quitApp:(id)sender{[NSApp terminate:nil];}
-(void)restartAll:(id)sender{if(editing)return;mousePane=-1;for(NSUInteger i=0;i<terms.count;i++)[self launch:i];}
-(void)rearrange:(id)sender{if(!editing)[self shuffle];}
-(void)armRespawn:(Term *)term item:(NSDictionary *)item {
 double seconds=[item[@"respawn"] doubleValue];
 term->respawnAt=seconds>0 ? nowSeconds()+seconds : 0;
}

-(void)applyConfiguration:(NSDictionary *)config items:(NSArray *)items {
 NSArray<Term *> *oldTerms=terms;
 NSArray<NSDictionary *> *oldItems=selected;
 BOOL oldSmooth=smooth;
 NSInteger oldPerformance=performance,oldRate=outputRate;
 BOOL oldPosition=positionKeys;
 [self readSessionSettings:config];
 activeConfiguration=config;
 sessionScenic=scenic;
 if(oldSmooth!=smooth){
  id<MTLRenderPipelineState> updated=[self rendererPipeline];
  if(updated)pipe=updated;
  else smooth=oldSmooth;
 }
 if(oldPerformance!=performance||oldRate!=outputRate)[self startPump];
 if(oldPosition!=positionKeys){
  if(timelineTerm&&[timelineTerm->name isEqual:@"rc2"])[self closeTimeline:nil];
  for(Term *term in oldTerms){
   if(![term->name isEqual:@"rc2"])continue;
   AppletTimelineState *state=[timelines objectForKey:term];
   if(!positionKeys){
    [state.keys filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id key,NSDictionary *bindings){
     return !positionAxis(key[@"parameter"]);
    }]];
    [state.draft removeObjectsForKeys:@[@"position-x",@"position-y"]];
   }
  }
 }
 [self layoutLiveBar];

 NSMutableArray<Term *> *nextTerms=[NSMutableArray new];
 NSMutableArray *nextItems=[NSMutableArray new];
 NSMutableIndexSet *starts=[NSMutableIndexSet new];
 NSMutableDictionary *enabled=[NSMutableDictionary new];
 for(NSDictionary *item in items){
  NSString *identifier=item[AppletIDKey];
  if(![item[@"enabled"] boolValue]){[closedAppletIDs removeObject:identifier];continue;}
  enabled[identifier]=item;
  if([closedAppletIDs containsObject:identifier])continue;
  NSUInteger match=[oldItems indexOfObjectPassingTest:^BOOL(NSDictionary *entry,NSUInteger index,BOOL *stop){
   return !oldTerms[index]->liveCopy&&[entry[AppletIDKey] isEqual:identifier];
  }];
  Term *term=match==NSNotFound?[[Term alloc]initWithName:[item[@"path"] lastPathComponent]]:oldTerms[match];
  if(match==NSNotFound||(oldPosition!=positionKeys&&liveRC2(item))||![processSettings(oldItems[match]) isEqual:processSettings(item)]){
   term->name=[item[@"path"] lastPathComponent];
   NSDictionary *prior=match==NSNotFound?nil:oldItems[match][@"parameters"];
   for(NSString *key in term.sessionValues.allKeys){
    id before=prior[key],after=item[@"parameters"][key];
    if((before!=after&&![before isEqual:after])||(positionAxis(key)&&!positionKeys))
     [term.sessionValues removeObjectForKey:key];
   }
   [starts addIndex:nextTerms.count];
  }else if([oldItems[match][@"respawn"] doubleValue]!=[item[@"respawn"] doubleValue]){
   [self armRespawn:term item:item];
  }
  [nextTerms addObject:term];
  [nextItems addObject:item];
 }

 for(NSUInteger i=0;i<oldTerms.count&&nextTerms.count<MaxPanes;i++){
  Term *term=oldTerms[i];
  NSDictionary *item=enabled[oldItems[i][AppletIDKey]];
  if(!term->liveCopy||!item)continue;
  if((oldPosition!=positionKeys&&liveRC2(item))||![processSettings(oldItems[i]) isEqual:processSettings(item)]){
   term->name=[item[@"path"] lastPathComponent];
   NSDictionary *prior=oldItems[i][@"parameters"];
   for(NSString *key in term.sessionValues.allKeys){
    id before=prior[key],after=item[@"parameters"][key];
    if((before!=after&&![before isEqual:after])||(positionAxis(key)&&!positionKeys))
     [term.sessionValues removeObjectForKey:key];
   }
   [starts addIndex:nextTerms.count];
  }else if([oldItems[i][@"respawn"] doubleValue]!=[item[@"respawn"] doubleValue]){
   [self armRespawn:term item:item];
  }
  [nextTerms addObject:term];
  [nextItems addObject:item];
 }

 Term *dragged=mousePane>=0?oldTerms[mousePane]:nil;
 if(timelineTerm){
  NSUInteger target=[nextTerms indexOfObjectIdenticalTo:timelineTerm];
  if(target==NSNotFound||!timelineOptions(nextItems[target]).count)[self closeTimeline:nil];
 }
 for(Term *term in oldTerms)if(![nextTerms containsObject:term])[term stop];
 terms=nextTerms;
 selected=nextItems;
 NSUInteger dragIndex=dragged?[terms indexOfObjectIdenticalTo:dragged]:NSNotFound;
 mousePane=dragIndex==NSNotFound?-1:(NSInteger)dragIndex;
 [self layout];
 [starts enumerateIndexesUsingBlock:^(NSUInteger i,BOOL *stop){[self launch:i];}];
 [self refreshAppletsMenu];
}

-(void)openPaneSettings:(NSMenuItem *)sender {
 if(editing||!window)return;
 NSUInteger index=[terms indexOfObjectIdenticalTo:sender.representedObject];
 if(index>=terms.count)return;
 settingsAppletID=selected[index][AppletIDKey];
 [self openSettings:sender];
 settingsAppletID=nil;
}

-(void)openSettings:(id)sender {
 if(editing||!window)return;
 editing=YES;
 applyRequested=NO;
 pendingConfiguration=nil;
 pendingItems=nil;
 [cycle invalidate];
 if(!syphonServer){
  settingsDrawTimer=[NSTimer timerWithTimeInterval:1.0/view.preferredFramesPerSecond repeats:YES block:^(NSTimer *timer){
   if(self->window.isVisible)[self->view draw];
  }];
  [NSRunLoop.mainRunLoop addTimer:settingsDrawTimer forMode:NSModalPanelRunLoopMode];
 }
 NSMutableArray *beforeDeck=[NSMutableArray new];
 for(Term *term in terms)[beforeDeck addObject:[term.liveValues copy]?:@{}];
 BOOL saved=[self configure];
 if(!saved||!applyRequested){
  for(NSUInteger i=0;i<terms.count&&i<beforeDeck.count;i++){
   Term *term=terms[i];
   NSDictionary *old=beforeDeck[i];
   for(NSDictionary *o in helpOptions(selected[i])){
    NSString *key=o[@"name"];
    if(![o[@"control"] isEqual:@"SLIDER"]||!term.liveValues[key]||[term.liveValues[key] isEqual:old[key]])continue;
    id prior=old[key]?:savedParameter(selected[i],o)?:o[@"default"];
    NSUInteger arg=[term->command indexOfObject:longFlag(key)];
    if(!old[key]&&arg!=NSNotFound&&arg+1<term->command.count)prior=term->command[arg+1];
    if(term->fd>=0&&[prior respondsToSelector:@selector(doubleValue)]){
     NSString *restore=[NSString stringWithFormat:@"set %@ %@\n",key,appletSliderString(o,[prior doubleValue])];
     NSData *data=[restore dataUsingEncoding:NSUTF8StringEncoding];
     write(term->fd,data.bytes,data.length);
    }
   }
   term.liveValues=[old mutableCopy];
  }
  if(liveTerm)[self showLiveParameter:nil];
 }
 [settingsDrawTimer invalidate];
 settingsDrawTimer=nil;
 editing=NO;
 if(saved&&applyRequested)[self applyConfiguration:pendingConfiguration items:pendingItems];
 else [self layout];
 pendingConfiguration=nil;
 pendingItems=nil;
 [self scheduleCycle];
 [window makeKeyAndOrderFront:nil];
}

-(id<MTLRenderPipelineState>)rendererPipeline {
 NSString *shader=@"#include <metal_stdlib>\nusing namespace metal; struct V {float2 p;float2 uv;float4 c;}; struct O {float4 p [[position]];float2 uv;float4 c;}; vertex O vs(uint i [[vertex_id]],constant V* v [[buffer(0)]]){return {float4(v[i].p,0,1),v[i].uv,v[i].c};} fragment float4 fs(O in [[stage_in]],texture2d<float> t [[texture(0)]]){constexpr sampler s(filter::nearest);float a=t.sample(s,in.uv).r;return float4(in.c.rgb,in.c.a*a);}";if(smooth)shader=[shader stringByReplacingOccurrencesOfString:@"filter::nearest" withString:@"filter::linear"];NSError *err=nil;id<MTLLibrary> lib=[gpu newLibraryWithSource:shader options:nil error:&err];MTLRenderPipelineDescriptor *pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=[lib newFunctionWithName:@"vs"];pd.fragmentFunction=[lib newFunctionWithName:@"fs"];pd.colorAttachments[0].pixelFormat=view.colorPixelFormat;pd.colorAttachments[0].blendingEnabled=YES;pd.colorAttachments[0].sourceRGBBlendFactor=MTLBlendFactorSourceAlpha;pd.colorAttachments[0].destinationRGBBlendFactor=MTLBlendFactorOneMinusSourceAlpha;
 id<MTLRenderPipelineState> pipeline=[gpu newRenderPipelineStateWithDescriptor:pd error:&err];
 if(!pipeline)NSLog(@"Metal pipeline: %@",err);
 return pipeline;
}
-(BOOL)startSyphonServer {
 if(!syphonMode||syphonServer)return YES;
 NSURL *framework=[NSBundle.mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"Syphon.framework" isDirectory:YES];
 NSBundle *bundle=framework?[NSBundle bundleWithURL:framework]:nil;
 NSError *error=nil;
 Class publisher=Nil;
 if([bundle loadAndReturnError:&error])publisher=[bundle classNamed:@"SyphonMetalServer"];
 if([publisher instancesRespondToSelector:@selector(initWithName:device:options:)]&&
    [publisher instancesRespondToSelector:@selector(publishFrameTexture:onCommandBuffer:imageRegion:flipped:)]&&
    [publisher instancesRespondToSelector:@selector(hasClients)]&&
    [publisher instancesRespondToSelector:@selector(stop)]){
  id<TermhostSyphonPublisher> allocation=[publisher alloc];
  syphonServer=[allocation initWithName:@"Metallity Render" device:gpu options:nil];
 }
 if(!syphonServer){
  NSAlert *alert=[NSAlert new];
  alert.messageText=@"Could not start Syphon output";
  alert.informativeText=error.localizedDescription?:@"Open Metallity.app built with a Metal-capable Syphon.framework.";
  [alert runModal];
  return NO;
 }
 return YES;
}

-(void)startSyphonFrames {
 [syphonFrameTimer invalidate];
 if(!syphonServer)return;
 if(!syphonActivity)
  syphonActivity=[NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                             reason:@"Publishing live Metallity frames"];
 view.paused=YES;
 view.enableSetNeedsDisplay=NO;
 [self rememberSyphonFrameSize];
 __weak Host *weak=self;
 double fps=outputRate?[rateNames()[outputRate] integerValue]:MAX(1,MIN(view.preferredFramesPerSecond,60));
 __block NSUInteger previewTick=0;
 syphonFrameTimer=[NSTimer timerWithTimeInterval:1.0/fps repeats:YES block:^(NSTimer *timer){
  Host *host=weak;
  if(!host||!host->view)return;
  [host rememberSyphonFrameSize];
  [host publishSyphonFrame];
  if(previewTick++%MAX(1,host->previewDivisor)==0&&[host canDrawSyphonPreview])[host->view draw];
 }];
 syphonFrameTimer.tolerance=0.001;
 [NSRunLoop.mainRunLoop addTimer:syphonFrameTimer forMode:NSRunLoopCommonModes];
 [NSRunLoop.mainRunLoop addTimer:syphonFrameTimer forMode:NSModalPanelRunLoopMode];
}

-(void)startPump {
 [pump invalidate];
 drainChunks=performance==2?16:performance==1?8:4;
 gpuSlots=dispatch_semaphore_create(performance==2?3:2);
 view.preferredFramesPerSecond=performance==2?120:performance==1?60:30;
 pump=[NSTimer timerWithTimeInterval:(performance==2?0.002:performance==1?0.004:0.008) repeats:YES block:^(NSTimer *timer){[self tick];}];
 [NSRunLoop.mainRunLoop addTimer:pump forMode:NSRunLoopCommonModes];
 [NSRunLoop.mainRunLoop addTimer:pump forMode:NSModalPanelRunLoopMode];
 [self startSyphonFrames];
}
-(void)applicationDidFinishLaunching:(NSNotification*)note {[self installMenu];if(![self configure]){[NSApp terminate:nil];return;}mousePane=-1;closedAppletIDs=[NSMutableSet new];lastLog=0;turn=0;stress=stressMode;duration=runDuration;started=nowSeconds();if(!gpu)gpu=MTLCreateSystemDefaultDevice();if(!gpu){NSLog(@"Metal unavailable");[NSApp terminate:nil];return;}if(![self startSyphonServer]){[NSApp terminate:nil];return;}queue=[gpu newCommandQueue];window=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,1200,760) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];window.title=@"METALLITY / Metal";window.collectionBehavior|=NSWindowCollectionBehaviorFullScreenPrimary;fullScreenTransition=NO;window.minSize=NSMakeSize(480,320);window.delegate=self;window.releasedWhenClosed=NO;view=[[MTKView alloc]initWithFrame:window.contentView.bounds device:gpu];view.delegate=self;view.framebufferOnly=!syphonServer;view.paused=syphonServer!=nil;view.preferredFramesPerSecond=performance==2?120:performance==1?60:30;view.clearColor=MTLClearColorMake(0,0,0,1);NSView *root=[[NSView alloc]initWithFrame:view.frame];root.wantsLayer=YES;root.layer.backgroundColor=NSColor.windowBackgroundColor.CGColor;window.contentView=root;view.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;[root addSubview:view];reactSocket=-1;[self installPaneBar:root];[self setSessionCornersRounded:YES];pipe=[self rendererPipeline];if(!pipe){[NSApp terminate:nil];return;}MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:2048 height:2048 mipmapped:NO];td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead;atlas=[gpu newTextureWithDescriptor:td];uint8_t white[32*32];memset(white,255,sizeof white);[atlas replaceRegion:MTLRegionMake2D(0,0,32,32) mipmapLevel:0 withBytes:white bytesPerRow:32];nextGlyph=1;glyphs=[NSMutableDictionary new];font=CTFontCreateWithName(CFSTR("Menlo"),22,NULL);NSMutableArray *tt=[NSMutableArray new];for(NSDictionary *item in selected)[tt addObject:[[Term alloc]initWithName:[item[@"path"] lastPathComponent]]];terms=tt;sessionScenic=scenic;[self refreshAppletsMenu];[window center];[window makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];
 int savedSplit=[activeConfiguration[@"split"] intValue],savedLeft=[activeConfiguration[@"left"] intValue];
 if(randomize&&savedSplit>=25&&savedSplit<=80&&savedLeft>=25&&savedLeft<=80){
  split=savedSplit;left=savedLeft;
  [self layout];
  for(NSUInteger i=0;i<terms.count;i++)[self launch:i];
 }else [self shuffle];
 [self scheduleCycle];__weak Host *weak=self;keyMonitor=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event){Host *host=weak;if(!host||host->editing||event.window!=host->window||[host->window.firstResponder isKindOfClass:NSTextView.class]||(event.modifierFlags&NSEventModifierFlagCommand))return event;NSString *k=event.charactersIgnoringModifiers.lowercaseString;if([k isEqual:@"q"]){[host openSettings:nil];return nil;}if([k isEqual:@"r"]){[host shuffle];return nil;}if([k isEqual:@"d"]){NSLog(@"Manual diagnostics requested");host->lastLog=0;return nil;}NSInteger n=k.integerValue;if(n>=1&&n<=host->terms.count){[host launch:n-1];return nil;}return event;}];mouseMonitor=[NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown|NSEventMaskLeftMouseDragged|NSEventMaskLeftMouseUp|NSEventMaskRightMouseDown) handler:^NSEvent *(NSEvent *e){Host *h=weak;if(e.type==NSEventTypeRightMouseDown)return h&&[h showPaneMenu:e]?nil:e;return h&&[h mouse:e]?nil:e;}];[self startPump];}
-(BOOL)overlay:(NSUInteger)i {if(!sessionScenic||terms[i]->liveCopy||[selected[i][@"tiledCopy"] boolValue]||![terms[i]->name isEqual:@"rc2"])return NO;for(Term *t in terms)if(![t->name isEqual:@"rc2"])return YES;return NO;}
-(void)layout {if(!terms)return;cols=MAX(8,(int)(view.bounds.size.width/8*resolution));rows=MAX(8,(int)(view.bounds.size.height/16*resolution));NSMutableArray *base=[NSMutableArray new];for(NSUInteger i=0;i<terms.count;i++)if(![self overlay:i])[base addObject:@(i)];NSUInteger n=base.count;
 if(n==3&&scenic){int a=MAX(2,MIN(cols-3,cols*split/100)),b=MAX(2,MIN(rows-3,rows*left/100));rects[[base[0] intValue]]=NSMakeRect(0,0,a,b);rects[[base[1] intValue]]=NSMakeRect(0,b+1,a,rows-b-1);rects[[base[2] intValue]]=NSMakeRect(a+1,0,cols-a-1,rows);}
 else {NSUInteger bands=n<=2?1:(n<=4?2:(n<=6?2:3));NSUInteger offset=0;int y=0;for(NSUInteger band=0;band<bands;band++){NSUInteger k=(n-offset)/(bands-band);int bottom=band+1==bands?rows:(randomize?MAX(y+1,MIN(rows-(int)(bands-band-1),y+(rows-y)*left/100)):(int)((band+1)*rows/bands));int x=0;for(NSUInteger j=0;j<k;j++){int end=j+1==k?cols:(randomize?MAX(x+1,MIN(cols-(int)(k-j-1),x+(cols-x)*split/100)):(int)((j+1)*cols/k));rects[[base[offset++] intValue]]=NSMakeRect(x,y,end-x,bottom-y);x=end;}y=bottom;}}
 [self updateTiles:base];
 for(NSUInteger i=0;i<terms.count;i++){BOOL o=[self overlay:i];if(o)rects[i]=NSMakeRect(0,0,cols,rows);NSInteger m=defaultScale(selected[i]);double factor=m?m:resolution;
  int w=MAX(1,(int)floor(rects[i].size.width/factor)),h=MAX(1,(int)floor(rects[i].size.height/factor));
  if([terms[i]->name isEqual:@"rc2"]&&(w<40||h<15)){
   double grow=MAX(40.0/w,15.0/h);
   w=(int)ceil(w*grow);h=(int)ceil(h*grow);
  }
  [terms[i] resize:w height:h];}
}
-(BOOL)caressSend:(Term*)t code:(int)code x:(int)x y:(int)y release:(BOOL)release {if(t->fd<0)return NO;char b[80];int n=snprintf(b,sizeof b,"\033[<%d;%d;%d%c",code,MAX(1,MIN(t->w,x)),MAX(1,MIN(t->h,y)),release?'m':'M');return write(t->fd,b,n)==n;}
-(void)caressTick:(NSUInteger)i now:(double)now {Term *t=terms[i];NSDictionary *item=selected[i];if(!legacyRC2(item)||![item[@"caress"] boolValue]||t->fd<0)return;double interval=MAX(1,MIN(300,[item[@"caressInterval"] doubleValue]?:30));if(mousePane==(NSInteger)i){t->caressDown=NO;t->caressLeft=0;t->caressAt=now+interval;return;}if(now<t->caressAt)return;if(t->caressDown){double f=MIN(1,(now-t->caressStart)/t->caressDuration),ease=f*f*(3-2*f);int x=t->caressX+lround(t->caressDX*ease),y=t->caressY+lround(t->caressDY*ease);if(![self caressSend:t code:f>=1?0:32 x:x y:y release:f>=1]){t->caressAt=now+.04;return;}if(f>=1){t->caressDown=NO;t->caressLeft--;t->caressAt=now+(t->caressLeft?.25+arc4random_uniform(650)/1000.:interval);}else t->caressAt=now+.04;return;}if(!t->caressLeft)t->caressLeft=1+arc4random_uniform(4);int x=MAX(1,t->w/2),y=MAX(1,t->h/2);for(int k=0;k<160;k++){int xx=arc4random_uniform((uint32_t)t->w),yy=arc4random_uniform((uint32_t)t->h);Cell c=t->cells[yy*t->w+xx];if(c.ch>32||c.bg){x=xx+1;y=yy+1;break;}}t->caressX=x;t->caressY=y;t->caressDX=(int)arc4random_uniform(9)-4;t->caressDY=(int)arc4random_uniform(5)-2;if(!t->caressDX&&!t->caressDY)t->caressDX=1;t->caressDuration=.7+arc4random_uniform(1400)/1000.;if([self caressSend:t code:0 x:x y:y release:NO]){t->caressDown=YES;t->caressStart=now;}t->caressAt=now+.04;}
-(BOOL)mouse:(NSEvent*)event {
 if(editing||event.window!=window||!tileEditor.hidden)return NO;
 if(event.type==NSEventTypeLeftMouseDown&&[self timelineContainsEvent:event]){
  mousePane=-1;
  return NO;
 }
 NSPoint point=[view convertPoint:event.locationInWindow fromView:nil];
 double col=point.x/view.bounds.size.width*cols;
 double row=(view.isFlipped?point.y:view.bounds.size.height-point.y)/view.bounds.size.height*rows;
 if(event.type==NSEventTypeLeftMouseDown){
  mousePane=-1;
  if(!NSPointInRect(point,view.bounds))return NO;
  for(NSInteger i=(NSInteger)terms.count-1;i>=0;i--){
   if(!NSPointInRect(NSMakePoint(col,row),rects[i]))continue;
   Term *term=terms[i];
   NSDictionary *item=selected[i];
   BOOL legacy=legacyRC2(item);
   BOOL mouseEnabled=legacy?[item[@"grab"] boolValue]:(term->mouseDragReporting&&term->mouseSGR);
   if(!mouseEnabled||term->fd<0)continue;
   if(legacy&&term->caressDown){
    [self caressSend:term code:0 x:term->caressX y:term->caressY release:YES];
    term->caressDown=NO;
    term->caressLeft=0;
   }
   mousePane=i;
   break;
  }
 }
 if(mousePane<0)return NO;
 Term *term=terms[mousePane];
 NSRect pane=rects[mousePane];
 int x=MAX(1,MIN(term->w,1+(int)((col-pane.origin.x)*term->w/pane.size.width)));
 int y=MAX(1,MIN(term->h,1+(int)((row-pane.origin.y)*term->h/pane.size.height)));
 BOOL release=event.type==NSEventTypeLeftMouseUp;
 int code=event.type==NSEventTypeLeftMouseDragged?32:0;
 char bytes[80];
 int length=snprintf(bytes,sizeof bytes,"\033[<%d;%d;%d%c",code,x,y,release?'m':'M');
 if(term->fd>=0)write(term->fd,bytes,length);
 if(release)mousePane=-1;
 return YES;
}
-(void)launch:(NSUInteger)i {Term *t=terms[i];NSDictionary *item=selected[i];if(mousePane==(NSInteger)i)mousePane=-1;NSArray *args=configuredFlags(item);NSMutableArray *cmd=[NSMutableArray arrayWithObject:item[@"path"]];[cmd addObjectsFromArray:args];if(legacyRC2(item)){[cmd addObjectsFromArray:@[@"--scenic",[item[@"rcPreset"] integerValue]==2?@"2":@"1"]];for(NSArray *spec in rcSpecs()){NSString *key=spec[0];double v=[(item[@"rcMotion"][key]?:spec[2]) doubleValue];if([item[@"rcRandom"] boolValue])v*=1+MAX(0,MIN(100,[item[@"rcVariation"] doubleValue]))/100.0*(2.0*arc4random()/UINT32_MAX-1);v=MAX([spec[3] doubleValue],MIN([spec[4] doubleValue],v));[cmd addObjectsFromArray:@[[ @"--" stringByAppendingString:key],[NSString stringWithFormat:@"%.6f",v]]];}if(item[@"rcBounce"]&&![item[@"rcBounce"] boolValue])[cmd addObject:@"--no-bounce"];}

 if(t.sessionValues.count){
  NSMutableDictionary *liveItem=[item mutableCopy];
  NSMutableDictionary *parameters=[item[@"parameters"] mutableCopy]?:[NSMutableDictionary new];
  [parameters addEntriesFromDictionary:t.sessionValues];
  liveItem[@"parameters"]=parameters;
  item=liveItem;
 }
 if(!positionKeys&&liveRC2(item)){
  NSMutableDictionary *copy=[item mutableCopy],*parameters=[item[@"parameters"] mutableCopy];
  [parameters removeObjectsForKeys:@[@"position-x",@"position-y"]];
  copy[@"parameters"]=parameters;
  [cmd addObjectsFromArray:helpArguments(copy)];
 }else [cmd addObjectsFromArray:helpArguments(item)];
 if(timelineOptions(item).count&&![cmd containsObject:@"--live"])[cmd addObject:@"--live"];
 NSDictionary *profile=entryProfile(item);
 NSDictionary *processEnvironment=profile[@"environment"];
 if(processEnvironment.count){
  NSMutableArray *env=[NSMutableArray arrayWithObject:@"/usr/bin/env"];
  for(NSString *key in processEnvironment)
   [env addObject:[NSString stringWithFormat:@"%@=%@",key,processEnvironment[key]]];
  [env addObjectsFromArray:cmd];
  cmd=env;
 }
 t->promptBytes=[profile[@"promptInput"][@"prompt"] dataUsingEncoding:NSUTF8StringEncoding];
 [t start:cmd];
 if([timelines objectForKey:t])[self tickTimeline:t now:nowSeconds()];
 t.liveValues=[t.sessionValues mutableCopy];
 if(t==liveTerm)[self showLiveParameter:nil];
 [self armRespawn:t item:item];t->caressDown=NO;t->caressLeft=0;t->caressAt=nowSeconds()+MAX(1,MIN(300,[item[@"caressInterval"] doubleValue]?:30));}

-(void)shuffle {split=randomize?25+arc4random_uniform(56):50;left=randomize?25+arc4random_uniform(56):50;[self layout];for(NSUInteger i=0;i<terms.count;i++)[self launch:i];}
-(void)scheduleCycle {
 [cycle invalidate];
 cycle=nil;
 if(!carnivalMode&&!stress)return;
 double delay=stress?2:interval;if(jitter&&!stress)delay+=variation*(2.0*arc4random()/UINT32_MAX-1);cycle=[NSTimer scheduledTimerWithTimeInterval:MAX(1,delay) repeats:NO block:^(NSTimer *t){if(!editing&&![self timelineIsPlaying])[self shuffle];[self scheduleCycle];}];}
-(BOOL)prefersPromptTerm:(NSDictionary *)preference {
 if(!preference)return NO;
 BOOL largePane=NO;
 for(NSUInteger i=0;i<terms.count;i++){
  if([terms[i]->name isEqual:preference[@"executable"]])
   largePane=rects[i].size.width*rects[i].size.height*2>cols*rows;
 }
 uint32_t oneIn=[preference[@"oneIn"] unsignedIntValue];
 return largePane&&oneIn&&arc4random_uniform(oneIn)==0;
}

-(void)typePromptResponse:(NSUInteger)i now:(double)now {
 Term *term=terms[i];
 if(term->fd<0||!term->promptBytes.length)return;
 if(term->promptReady&&!term->typing){
  term->promptReady=NO;
  NSDictionary *item=selected[i];
  NSDictionary *input=entryProfile(item)[@"promptInput"];
  NSString *pool=item[input[@"termsSetting"]];
  NSMutableArray *choices=[NSMutableArray new];
  for(NSString *word in [pool componentsSeparatedByString:@","]){
   NSString *query=[word stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
   if(query.length)[choices addObject:query];
  }
  NSArray *termsToType=choices.count?choices:input[@"fallbackTerms"];
  if(!termsToType.count)return;
  NSDictionary *preference=input[@"largePanePreference"];
  NSString *query=[self prefersPromptTerm:preference]?preference[@"term"]:termsToType[arc4random_uniform((uint32_t)termsToType.count)];
  term->typing=[[query stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
  term->typingIndex=0;
  term->typeAt=now+0.4;
 }
 if(term->typing&&now>=term->typeAt){
  const char *bytes=term->typing.bytes;
  if(write(term->fd,bytes+term->typingIndex,1)==1){
   if(++term->typingIndex==term->typing.length)term->typing=nil;
   else term->typeAt=now+0.04+arc4random_uniform(110)/1000.0;
  }
 }
}

-(void)tick {double now=nowSeconds();[self reactAt:now];for(NSUInteger j=0;j<terms.count;j++){NSUInteger i=(turn+j)%terms.count;Term *t=terms[i];[t drain];[self tickTimeline:t now:now];if(t->respawnAt>0&&now>=t->respawnAt&&!(t==timelineTerm&&[self timelineIsPlaying])){[self launch:i];continue;}[self caressTick:i now:now];[self typePromptResponse:i now:now];if(t->fd<0&&t->respawnAt==0&&t->retryAt>0&&now>=t->retryAt)[self launch:i];else if(t->fd>=0&&now-t->lastRX>45&&([t->name isEqual:@"pixelglyph"]||[t->name isEqual:@"rc2"])){NSLog(@"WATCHDOG %@ idle",t->name);[self launch:i];}}turn++;if(now-lastLog>=60){lastLog=now;struct rusage ru;getrusage(RUSAGE_SELF,&ru);NSLog(@"HEALTH elapsed=%.0f maxrss=%ld",now-started,ru.ru_maxrss);for(Term *t in terms)NSLog(@"%@ pid=%d fd=%d bytes=%llu idle=%.1f",t->name,t->pid,t->fd,(unsigned long long)t->received,now-t->lastRX);if(stress&&terms.count)[self launch:arc4random_uniform((uint32_t)terms.count)];}if(duration>0&&now-started>=duration)[NSApp terminate:nil];}
-(int)glyph:(uint32_t)c {NSNumber *key=@(c),*v=glyphs[key];if(v)return v.intValue;if(nextGlyph>=4096)return 0;int slot=nextGlyph++;uint8_t data[32*32]={0};CGColorSpaceRef cs=CGColorSpaceCreateDeviceGray();CGContextRef ctx=CGBitmapContextCreate(data,32,32,8,32,cs,(CGBitmapInfo)kCGImageAlphaNone);CGColorSpaceRelease(cs);if(!ctx)return 0;CGContextSetGrayFillColor(ctx,1,1);CGContextSetTextMatrix(ctx,CGAffineTransformIdentity);NSString *str=[[NSString alloc]initWithBytes:&c length:4 encoding:NSUTF32LittleEndianStringEncoding];if(str){NSAttributedString *as=[[NSAttributedString alloc]initWithString:str attributes:@{(__bridge NSString*)kCTFontAttributeName:(__bridge id)font,(__bridge NSString*)kCTForegroundColorFromContextAttributeName:@YES}];CTLineRef line=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);CGContextSetTextPosition(ctx,0,6);CTLineDraw(line,ctx);CFRelease(line);}CGContextRelease(ctx);[atlas replaceRegion:MTLRegionMake2D(slot%64*32,slot/64*32,32,32) mipmapLevel:0 withBytes:data bytesPerRow:32];glyphs[key]=@(slot);return slot;}
-(void)quad:(NSMutableData*)d x:(float)x y:(float)y w:(float)w h:(float)h color:(uint32_t)c slot:(int)s glyph:(BOOL)g {float l=2*x/cols-1,r=2*(x+w)/cols-1,t=1-2*y/rows,b=1-2*(y+h)/rows;float u=(s%64*32+.5)/2048.,v=(s/64*32+.5)/2048.,u2=u+(g?15:1)/2048.,v2=v+(g?31:1)/2048.;vector_float4 col={(c>>16&255)/255.,(c>>8&255)/255.,(c&255)/255.,1};Vertex a[]={{{l,t},{u,v},col},{{l,b},{u,v2},col},{{r,b},{u2,v2},col},{{l,t},{u,v},col},{{r,b},{u2,v2},col},{{r,t},{u2,v},col}};[d appendBytes:a length:sizeof a];}
-(NSMutableData *)sessionVertices {
 NSMutableData *data=[NSMutableData data];
 for(NSUInteger pass=0;pass<2;pass++){
  for(NSUInteger i=0;i<terms.count;i++){
   if([self overlay:i]!=(pass==1))continue;
   Term *term=terms[i];
   if(!term->w||!term->h)continue;
   const Cell *display=[term displayCells];
   NSRect r=rects[i];
   float dx=(float)r.size.width/term->w,dy=(float)r.size.height/term->h;
   for(int y=0;y<term->h;y++){
    for(int x=0;x<term->w;x++){
     Cell cell=display[y*term->w+x];
     float px=r.origin.x+x*dx,py=r.origin.y+y*dy;
     if(cell.bg)[self quad:data x:px y:py w:dx h:dy color:cell.bg slot:0 glyph:NO];
     if(cell.ch>32&&cell.fg){
      int slot=[self glyph:cell.ch];
      if(slot)[self quad:data x:px y:py w:dx h:dy color:cell.fg slot:slot glyph:YES];
     }
    }
   }
  }
 }
 return data;
}

-(BOOL)canDrawSyphonPreview {
 return window.isVisible&&!window.isMiniaturized&&!NSApp.isHidden&&window.isOnActiveSpace&&
        (window.occlusionState&NSWindowOcclusionStateVisible);
}

-(void)rememberSyphonFrameSize {
 // AppKit can report a zero drawable size when the window is on another
 // Space. Hold the last usable dimensions during hiding and transitions.
 if(syphonFrameSize.width>0&&syphonFrameSize.height>0&&
    (fullScreenTransition||!window.isVisible||window.isMiniaturized||!window.isOnActiveSpace))return;
 CGSize size=view.drawableSize;
 if(size.width<=0||size.height<=0){
  if(syphonFrameSize.width&&syphonFrameSize.height)return;
  size=[view convertRectToBacking:view.bounds].size;
 }
 CGFloat scale=[scaleNames()[outputScale] integerValue]/100.0;
 if(outputAspect){
  NSArray *parts=[aspectNames()[outputAspect] componentsSeparatedByString:@":"];
  CGFloat w=[parts[0] doubleValue],h=[parts[1] doubleValue];
  CGFloat units=MAX(1,round(MIN(size.width/w,size.height/h)*scale));
  syphonFrameSize=CGSizeMake(w*units,h*units);
 }else syphonFrameSize=CGSizeMake(MAX(1,round(size.width*scale)),MAX(1,round(size.height*scale)));
}

-(id<MTLTexture>)syphonTarget {
 NSUInteger width=(NSUInteger)syphonFrameSize.width,height=(NSUInteger)syphonFrameSize.height;
 if(!width||!height)return syphonTexture;
 MTLPixelFormat format=view.colorPixelFormat;
 if(syphonTexture.width!=width||syphonTexture.height!=height||syphonTexture.pixelFormat!=format){
  MTLTextureDescriptor *descriptor=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                    width:width height:height mipmapped:NO];
  descriptor.storageMode=MTLStorageModePrivate;
  descriptor.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
  syphonTexture=[gpu newTextureWithDescriptor:descriptor];
  syphonTexture.label=@"Metallity Syphon frame";
 }
 return syphonTexture;
}

-(BOOL)encodeSession:(id<MTLCommandBuffer>)command pass:(MTLRenderPassDescriptor *)pass {
 if(!pass)return NO;
 NSMutableData *vertices=[self sessionVertices];
 id<MTLBuffer> buffer=vertices.length?[gpu newBufferWithBytes:vertices.bytes length:vertices.length
                                                     options:MTLResourceStorageModeShared]:nil;
 id<MTLRenderCommandEncoder> encoder=[command renderCommandEncoderWithDescriptor:pass];
 if(!encoder)return NO;
 [encoder setRenderPipelineState:pipe];
 [encoder setFragmentTexture:atlas atIndex:0];
 if(buffer){
  [encoder setVertexBuffer:buffer offset:0 atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertices.length/sizeof(Vertex)];
 }
 [encoder endEncoding];
 return YES;
}

-(void)commitFrame:(id<MTLCommandBuffer>)command slot:(dispatch_semaphore_t)slot {
 [command addCompletedHandler:^(id<MTLCommandBuffer> finished){dispatch_semaphore_signal(slot);}];
 [command commit];
}

-(void)publishSyphonFrame {
 if(!terms||!pipe||!gpuSlots)return;
 if(!syphonServer.hasClients){publishedSyphonFrame=nil;return;}
 dispatch_semaphore_t slot=gpuSlots;
 if(dispatch_semaphore_wait(slot,DISPATCH_TIME_NOW))return;

 id<MTLTexture> frame=[self syphonTarget];
 if(!frame){dispatch_semaphore_signal(slot);return;}
 MTLRenderPassDescriptor *pass=[MTLRenderPassDescriptor renderPassDescriptor];
 MTLRenderPassColorAttachmentDescriptor *color=pass.colorAttachments[0];
 color.texture=frame;
 color.loadAction=MTLLoadActionClear;
 color.storeAction=MTLStoreActionStore;
 color.clearColor=view.clearColor;

 id<MTLCommandBuffer> command=[queue commandBuffer];
 if(![self encodeSession:command pass:pass]){dispatch_semaphore_signal(slot);return;}
 [syphonServer publishFrameTexture:frame onCommandBuffer:command
                       imageRegion:NSMakeRect(0,0,frame.width,frame.height) flipped:NO];
 [self commitFrame:command slot:slot];
 // Preview blits use this same command queue, after the frame is submitted.
 publishedSyphonFrame=frame;
}

-(void)drawInMTKView:(MTKView *)metalView {
 if(!terms||!pipe||!gpuSlots)return;
 if(syphonServer&&![self canDrawSyphonPreview])return;
 dispatch_semaphore_t slot=gpuSlots;
 if(dispatch_semaphore_wait(slot,DISPATCH_TIME_NOW))return;

 id<CAMetalDrawable> drawable=metalView.currentDrawable;
 if(!drawable){dispatch_semaphore_signal(slot);return;}
 id<MTLCommandBuffer> command=[queue commandBuffer];
 id<MTLTexture> frame=publishedSyphonFrame;
 if(frame&&frame.width==drawable.texture.width&&frame.height==drawable.texture.height&&
    frame.pixelFormat==drawable.texture.pixelFormat){
  id<MTLBlitCommandEncoder> blit=[command blitCommandEncoder];
  if(!blit){dispatch_semaphore_signal(slot);return;}
  [blit copyFromTexture:frame sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
             sourceSize:MTLSizeMake(frame.width,frame.height,1) toTexture:drawable.texture
        destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
  [blit endEncoding];
 }else if(![self encodeSession:command pass:metalView.currentRenderPassDescriptor]){
  dispatch_semaphore_signal(slot);
  return;
 }
 [command presentDrawable:drawable];
 [self commitFrame:command slot:slot];
}
-(void)mtkView:(MTKView*)v drawableSizeWillChange:(CGSize)s {
 if(v==view)[self layout];
}
-(void)setSessionCornersRounded:(BOOL)rounded {
 view.layer.cornerRadius=rounded?12:0;
 view.layer.masksToBounds=rounded;
}

-(void)toggleSessionFullScreen:(id)sender {
 if(window&&!editing&&!returningToMenu&&!fullScreenTransition&&window.isVisible&&!window.isMiniaturized)
  [window toggleFullScreen:sender];
}

-(void)windowWillEnterFullScreen:(NSNotification *)notification {
 if(notification.object!=window)return;
 fullScreenTransition=YES;
 [self setSessionCornersRounded:NO];
}

-(void)windowWillExitFullScreen:(NSNotification *)notification {
 if(notification.object==window)fullScreenTransition=YES;
}

-(void)finishFullScreenTransition {
 fullScreenTransition=NO;
 [self setSessionCornersRounded:!(window.styleMask&NSWindowStyleMaskFullScreen)];
 [self layout];
}

-(void)windowDidEnterFullScreen:(NSNotification *)notification {
 if(notification.object==window)[self finishFullScreenTransition];
}

-(void)windowDidExitFullScreen:(NSNotification *)notification {
 if(notification.object==window)[self finishFullScreenTransition];
}

-(void)windowDidFailToEnterFullScreen:(NSWindow *)failedWindow {
 if(failedWindow==window)[self finishFullScreenTransition];
}

-(void)windowDidFailToExitFullScreen:(NSWindow *)failedWindow {
 if(failedWindow==window)[self finishFullScreenTransition];
}

-(void)windowDidEndLiveResize:(NSNotification *)notification {
 if(notification.object==window&&!editing&&!fullScreenTransition&&![self timelineIsPlaying])[self restartAll:nil];
}
-(BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)s{return NO;}
-(BOOL)windowShouldClose:(NSWindow *)sender{if(sender==window){[NSApp terminate:nil];return NO;}return YES;}
-(void)returnToMenu{if(returningToMenu)return;returningToMenu=YES;[self applicationWillTerminate:nil];keyMonitor=nil;mouseMonitor=nil;view.paused=YES;view.delegate=nil;window.delegate=nil;[window orderOut:nil];terms=nil;view=nil;window=nil;[self refreshAppletsMenu];if(font){CFRelease(font);font=NULL;}showControlDeck=YES;stressMode=NO;runDuration=0;dispatch_async(dispatch_get_main_queue(),^{self->returningToMenu=NO;[self applicationDidFinishLaunching:nil];});}
-(void)saveSessionAtExit {
 if(!activeConfiguration||!terms||terms.count!=selected.count||stress||saveOnlyPending||editing)return;
 // Preserve the user's catalogue, including entries disabled before launch.
 NSMutableDictionary *out=[activeConfiguration mutableCopy];
 NSMutableArray *catalog=[NSMutableArray new];
 NSMutableDictionary *byID=[NSMutableDictionary new];
 for(NSDictionary *saved in activeConfiguration[@"toys"]){
  NSMutableDictionary *item=[saved mutableCopy];
  item[@"enabled"]=@NO;
  [catalog addObject:item];
  byID[item[AppletIDKey]]=item;
 }
 for(NSUInteger i=0;i<terms.count;i++){
  Term *term=terms[i];
  NSDictionary *entry=selected[i];
  NSMutableDictionary *item=byID[entry[AppletIDKey]];
  if(!item)continue;
  if(term->liveCopy){
   item=[entry mutableCopy];
   [item removeObjectsForKeys:@[@"_helpOptions",@"_timelineOptions"]];
   item[AppletIDKey]=NSUUID.UUID.UUIDString;
   item[@"tiledCopy"]=@YES;
   [catalog addObject:item];
  }
  item[@"enabled"]=@YES;
  NSMutableDictionary *values=[item[@"parameters"] mutableCopy]?:[NSMutableDictionary new];
  for(NSDictionary *option in helpOptions(entry)){
   NSString *key=option[@"name"];
   if(positionAxis(key)&&!positionKeys)continue;
   if(term.sessionValues[key])values[key]=term.sessionValues[key];
  }
  if(values.count)item[@"parameters"]=values;
 }
 out[@"toys"]=catalog;
 out[@"split"]=@(split);
 out[@"left"]=@(left);
 NSError *error=nil;
 if(!saveConfigIfCurrent(out,exitBaseline,&error))
  NSLog(@"Session save skipped: %@",error.localizedDescription?:@"Configuration changed in another instance");
}

-(void)applicationWillTerminate:(NSNotification*)n {
 [window makeFirstResponder:nil];
 [self saveSessionAtExit];
 [self closeTimeline:nil];
 liveTerm=nil;
 liveControl=nil;
 editorLeft=nil;
 [self endReaction];
 tileEditor=nil;tileOwners=tileIndices=nil;manualTiles=NO;mosaic.used=0;
 paneBar=nil;editButton=reactButton=nil;paneHint=nil;
 liveBar=liveEditor=nil;
 liveApplet=liveParameter=nil;
 timelines=nil;
 [syphonFrameTimer invalidate];
 syphonFrameTimer=nil;
 if(syphonActivity){
  [NSProcessInfo.processInfo endActivity:syphonActivity];
  syphonActivity=nil;
 }
 if(!returningToMenu&&syphonServer){
  id<MTLCommandBuffer> drain=[queue commandBuffer];
  [drain commit];
  [drain waitUntilCompleted];
  [syphonServer stop];
  syphonServer=nil;
 }
 publishedSyphonFrame=nil;
 syphonTexture=nil;
 syphonFrameSize=CGSizeZero;
 if(keyMonitor)[NSEvent removeMonitor:keyMonitor];if(mouseMonitor)[NSEvent removeMonitor:mouseMonitor];[settingsDrawTimer invalidate];[cycle invalidate];[art invalidate];[pump invalidate];for(Term *t in terms)[t stop];NSLog(@"SHUTDOWN elapsed=%.0f",nowSeconds()-started);}
@end
int main(int argc,const char **argv){@autoreleasepool{setlocale(LC_ALL,"");setenv("TERM","xterm-256color",1);setenv("COLORTERM","truecolor",1);syphonMode=[[NSBundle.mainBundle objectForInfoDictionaryKey:@"TermhostSyphonDefault"] boolValue];for(int i=1;i<argc;i++){if(!strcmp(argv[i],"--syphon"))syphonMode=YES;else if(!strcmp(argv[i],"--no-syphon"))syphonMode=NO;else if(!strcmp(argv[i],"--resume"))showControlDeck=NO;else if(!strcmp(argv[i],"--configure"))showControlDeck=YES;else if(!strcmp(argv[i],"--stress"))stressMode=YES;else if(!strcmp(argv[i],"--duration")&&i+1<argc)runDuration=atof(argv[++i]);else if(chdir(argv[i])){perror("chdir");return 1;}}NSApplication *app=[NSApplication sharedApplication];[app setActivationPolicy:NSApplicationActivationPolicyRegular];Host *host=[Host new];app.delegate=host;[app run];}return 0;}
