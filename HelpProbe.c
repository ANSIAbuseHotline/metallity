#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include "HelpProbe.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

double helpMonotonicTime(void)
{
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC,&time);
    return time.tv_sec+time.tv_nsec/1e9;
}

static int spawnHelp(const char *binary,const char *option,int readEnd,int writeEnd,pid_t *pid)
{
    posix_spawn_file_actions_t actions;
    int error=posix_spawn_file_actions_init(&actions);
    if(error)return error;
    posix_spawnattr_t attributes;
    error=posix_spawnattr_init(&attributes);
    if(error){
        posix_spawn_file_actions_destroy(&actions);
        return error;
    }
    error=posix_spawnattr_setflags(&attributes,POSIX_SPAWN_SETPGROUP);
    if(!error)error=posix_spawnattr_setpgroup(&attributes,0);
    if(!error)error=posix_spawn_file_actions_addopen(&actions,STDIN_FILENO,"/dev/null",O_RDONLY,0);
    if(!error)error=posix_spawn_file_actions_addopen(&actions,STDERR_FILENO,"/dev/null",O_WRONLY,0);
    if(!error)error=posix_spawn_file_actions_adddup2(&actions,writeEnd,STDOUT_FILENO);
    if(!error)error=posix_spawn_file_actions_addclose(&actions,readEnd);
    if(!error)error=posix_spawn_file_actions_addclose(&actions,writeEnd);
    // A version request runs independently of the normal --help NAME query.
    int version=option && strcmp(option,"--version")==0;
    char *args[]={(char *)binary,version?"--version":"--help",version?NULL:(char *)option,NULL};
    if(!error)error=posix_spawn(pid,binary,&actions,&attributes,args,environ);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    return error;
}

int readAppletHelp(const char *binary,const char *option,double deadline,
                   char *output,size_t capacity,size_t *length)
{
    *length=0;
    if(!capacity || deadline<=helpMonotonicTime())return -1;
    int pipeEnds[2];
    if(pipe(pipeEnds))return -1;
    // Private descriptors avoid collisions if Termhost was launched with closed stdio.
    int readEnd=fcntl(pipeEnds[0],F_DUPFD_CLOEXEC,3);
    int writeEnd=fcntl(pipeEnds[1],F_DUPFD_CLOEXEC,3);
    close(pipeEnds[0]);
    close(pipeEnds[1]);
    pid_t pid;
    if(readEnd<0||writeEnd<0||fcntl(readEnd,F_SETFL,O_NONBLOCK)<0||
       spawnHelp(binary,option,readEnd,writeEnd,&pid)){
        if(readEnd>=0)close(readEnd);
        if(writeEnd>=0)close(writeEnd);
        return -1;
    }
    close(writeEnd);

    int eof=0,finished=0,status=0;
    while(helpMonotonicTime()<deadline){
        if(!eof){
            struct pollfd pipeRead={readEnd,POLLIN,0};
            int ready=poll(&pipeRead,1,10);
            if(ready<0&&errno!=EINTR)break;
            if(pipeRead.revents&(POLLERR|POLLNVAL))break;
            if(pipeRead.revents&(POLLIN|POLLHUP)){
                char chunk[4096];
                ssize_t count=read(readEnd,chunk,sizeof(chunk));
                if(count<0&&errno!=EINTR&&errno!=EAGAIN)break;
                if(count==0)eof=1;
                if(count>0){
                    if((size_t)count>capacity-*length)break;
                    memcpy(output+*length,chunk,(size_t)count);
                    *length+=(size_t)count;
                }
            }
        }else if(!finished){
            struct timespec delay={0,10000000};
            nanosleep(&delay,NULL);
        }
        if(!finished){
            pid_t done=waitpid(pid,&status,WNOHANG);
            if(done<0&&errno!=EINTR)break;
            finished=done==pid;
        }
        if(eof&&finished){
            close(readEnd);
            return WIFEXITED(status)&&WEXITSTATUS(status)==0?0:-1;
        }
    }
    close(readEnd);
    kill(-pid,SIGKILL);
    if(!finished){
        kill(pid,SIGKILL);
        while(waitpid(pid,NULL,0)<0&&errno==EINTR){}
    }
    return -1;
}
