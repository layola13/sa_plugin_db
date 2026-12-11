/* Local benchmark/control only. Do not link this driver into any product.
   driver write|verify base|candidate|sqlite LIBDB NEW_OWNED_DIR N_TX ROWS_PER_TX
   Header-independent SQLite public v3 ABI (system control library only). */
#define _POSIX_C_SOURCE 200809L
#include <dlfcn.h>
#include <dirent.h>
#include <inttypes.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
extern const char *sqlite3_libversion(void);
extern int sqlite3_open_v2(const char *,sqlite3 **,int,const char *);
extern int sqlite3_close(sqlite3 *);
extern int sqlite3_exec(sqlite3 *,const char *,int(*)(void*,int,char**,char**),void *,char **);
extern int sqlite3_prepare_v2(sqlite3 *,const char *,int,sqlite3_stmt **,const char **);
extern int sqlite3_bind_int64(sqlite3_stmt *,int,int64_t);
extern int sqlite3_step(sqlite3_stmt *),sqlite3_reset(sqlite3_stmt *),sqlite3_finalize(sqlite3_stmt *);
extern int64_t sqlite3_column_int64(sqlite3_stmt *,int);
extern const unsigned char *sqlite3_column_text(sqlite3_stmt *,int);

typedef uint64_t U; typedef uint32_t S; typedef const char *B;
typedef struct { U rows,segments,epoch,locked; } Info;
typedef struct { U rows,columns,width,epoch; } Snapshot;
typedef struct { U id; int64_t cents; } Row;
_Static_assert(sizeof(Row)==16 && sizeof(Info)==32 && sizeof(Snapshot)==32,"native ABI");
typedef struct { U begin_ns,stage_ns,commit_ns; } Sample;
typedef struct {
 S(*init)(B,U,B,U,B,U,Info*); S(*index)(B,U,B,U,U,S,Info*);
 S(*begin)(B,U,B,U,void**); S(*insert)(void*,const void*,U,Info*); S(*commit)(void*,Info*);
 S(*open)(B,U,B,U,void**); S(*snapshot)(void*,Snapshot*); S(*find)(void*,U,U,U*,U*);
 S(*row)(void*,U,void*,U); S(*close)(void*);
} Api;
#define MUST(x) do { if (!(x)) {fprintf(stderr,"guard at %s:%d: %s\n",__FILE__,__LINE__,#x); exit(2);} } while(0)
#define OK(x) do {int rc_=(int)(x); if(rc_){fprintf(stderr,"status %d at line %d\n",rc_,__LINE__);exit(2);} } while(0)
static const char nt[]="Orders_2026", schema_file[]="Orders_2026.sadb-schema";
static U now(clockid_t c){struct timespec t; OK(clock_gettime(c,&t));return (U)t.tv_sec*UINT64_C(1000000000)+(U)t.tv_nsec;}
static U wall(void){return now(CLOCK_MONOTONIC);}
static U cpu(void){return now(CLOCK_PROCESS_CPUTIME_ID);}
static Row order(U id){Row r={id,(int64_t)((id*31u)%10013u)-5000};return r;}
static U hash_row(U h,Row row){const unsigned char *p=(const unsigned char*)&row;for(size_t i=0;i<sizeof row;i++) h=(h^p[i])*UINT64_C(1099511628211);return h;}
static void *load_api(Api *a,const char *file){
 void *lib=dlopen(file,RTLD_NOW|RTLD_LOCAL);if(!lib){fputs(dlerror(),stderr);exit(2);}
 #define FN(field,label) do{void *sym=dlsym(lib,"sa_db_" label);MUST(sym && sizeof(a->field)==sizeof(sym));memcpy(&a->field,&sym,sizeof(sym));}while(0)
 FN(init,"init_schema");FN(index,"create_u64_index");FN(begin,"tx_begin");FN(insert,"tx_insert_row");
 FN(commit,"tx_commit");FN(open,"open_read_table");FN(snapshot,"snapshot_info_handle");FN(find,"find_u64_handle");
 FN(row,"get_row_handle");FN(close,"close_read_table");
 #undef FN
 return lib;
}
static void empty_owned(const char *root){
 DIR *dir=opendir(root);MUST(dir);struct dirent *d;while((d=readdir(dir))) MUST(!strcmp(d->d_name,".")||!strcmp(d->d_name,".."));OK(closedir(dir));
}
static sqlite3_stmt *stmt(sqlite3 *s,const char *text){sqlite3_stmt *q=NULL;OK(sqlite3_prepare_v2(s,text,-1,&q,NULL));MUST(q);return q;}
static void sql(sqlite3 *s,const char *q){OK(sqlite3_exec(s,q,NULL,NULL,NULL));}
static void verify_setting(sqlite3 *s,const char *q,const char *want){sqlite3_stmt *p=stmt(s,q);MUST(sqlite3_step(p)==100);MUST(!strcmp((const char*)sqlite3_column_text(p,0),want));MUST(sqlite3_step(p)==101);OK(sqlite3_finalize(p));}
static void emit_samples(Sample *s,U n,U work_cpu,U wall_ns, const char *version){
 printf("META,%"PRIu64",%"PRIu64",%s\n",work_cpu,wall_ns,version);
 for(U t=0;t<n;t++)printf("T,%"PRIu64",%"PRIu64",%"PRIu64",%"PRIu64"\n",t+1,s[t].begin_ns,s[t].stage_ns,s[t].commit_ns);
}
static void plugin_write(Api a,const char *root,U n,U w,Row *rows,Sample *m){
 Info info={0};char schema[180];int count=snprintf(schema,sizeof schema,"#def MAX_ROWS = %"PRIu64"\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n",n*w+1);
 MUST(count>0 && (size_t)count<sizeof schema);
 OK(a.init(root,strlen(root),schema_file,strlen(schema_file),schema,(U)count,&info));
 OK(a.index(root,strlen(root),nt,strlen(nt),0,1,&info));U epoch=info.epoch;
 U c0=cpu(),start=wall();
 for(U t=0;t<n;t++){void *h=NULL;U a0=wall();OK(a.begin(root,strlen(root),nt,strlen(nt),&h));MUST(h);
  U a1=wall();for(U j=0;j<w;j++)OK(a.insert(h,&rows[t*w+j],sizeof(Row),&info));
  U a2=wall();OK(a.commit(h,&info));U a3=wall();MUST(info.rows==(t+1)*w && info.epoch==epoch+t+1);
  m[t]=(Sample){a1-a0,a2-a1,a3-a2};}
 U end=wall(), c1=cpu();emit_samples(m,n,c1-c0,end-start,"plugin");
}
static void plugin_verify(Api a,const char *root,U total,U txs){
 void *h=NULL;Snapshot state={0};OK(a.open(root,strlen(root),nt,strlen(nt),&h));MUST(h);OK(a.snapshot(h,&state));
 MUST(state.rows==total && state.columns==2 && state.width==16 && state.epoch==1+txs);
 U hash=UINT64_C(14695981039346656037);for(U id=1;id<=total;id++){U found=0,idx=0;Row row={0};OK(a.find(h,0,id,&found,&idx));MUST(found==1 && idx<total);
 OK(a.row(h,idx,&row,sizeof row));Row expected=order(id);MUST(row.id==expected.id && row.cents==expected.cents);hash=hash_row(hash,row);}
 OK(a.close(h));printf("V,%"PRIu64",%016"PRIx64"\n",total,hash);
}
static void sqlite_order(const char *root,int write,U n,U w,Row *rows,Sample *m){
 char file[PATH_MAX];int len=snprintf(file,sizeof file,"%s/orders.sqlite",root);MUST(len>0 && len<(int)sizeof file);
 sqlite3 *s=NULL;/* new only when running the writer */OK(sqlite3_open_v2(file,&s,write?6:1,NULL));
 if(write){verify_setting(s,"PRAGMA journal_mode=WAL","wal");sql(s,"PRAGMA synchronous=FULL");verify_setting(s,"PRAGMA synchronous","2");
  sql(s,"CREATE TABLE orders(id INTEGER PRIMARY KEY, cents INTEGER NOT NULL)");
  sqlite3_stmt *q=stmt(s,"INSERT INTO orders(id,cents) VALUES (?,?)");U c0=cpu(),start=wall();
  for(U t=0;t<n;t++){U a0=wall();sql(s,"BEGIN IMMEDIATE");U a1=wall();
   for(U j=0;j<w;j++){Row r=rows[t*w+j];OK(sqlite3_bind_int64(q,1,(int64_t)r.id));OK(sqlite3_bind_int64(q,2,r.cents));MUST(sqlite3_step(q)==101);OK(sqlite3_reset(q));}
   U a2=wall();sql(s,"COMMIT");U a3=wall();m[t]=(Sample){a1-a0,a2-a1,a3-a2};}
  U end=wall(),c1=cpu();OK(sqlite3_finalize(q));emit_samples(m,n,c1-c0,end-start,sqlite3_libversion());
 }else{
  verify_setting(s,"PRAGMA journal_mode","wal");verify_setting(s,"PRAGMA quick_check","ok");sqlite3_stmt *q=stmt(s,"SELECT count(*) FROM orders");
  MUST(sqlite3_step(q)==100 && (U)sqlite3_column_int64(q,0)==n*w);OK(sqlite3_finalize(q));
  q=stmt(s,"SELECT id,cents FROM orders WHERE id=?");U hash=UINT64_C(14695981039346656037);
  for(U id=1;id<=n*w;id++){OK(sqlite3_bind_int64(q,1,(int64_t)id));MUST(sqlite3_step(q)==100);Row r={(U)sqlite3_column_int64(q,0),sqlite3_column_int64(q,1)};
   Row expected=order(id);MUST(r.id==expected.id && r.cents==expected.cents);hash=hash_row(hash,r);MUST(sqlite3_step(q)==101);OK(sqlite3_reset(q));}
  OK(sqlite3_finalize(q));printf("V,%"PRIu64",%016"PRIx64"\n",n*w,hash);
 }OK(sqlite3_close(s));
}
static U number(const char *arg){char *end=NULL;long n=strtol(arg,&end,10);MUST(*arg && end && !*end && n>=1 && n<=20000);return (U)n;}
int main(int argc,char **argv){
 MUST(argc==7 && !getenv("SA_DB_UNSAFE_NO_SYNC"));const uint16_t le=1;MUST(*(const unsigned char*)&le==1);
 int write=!strcmp(argv[1],"write");MUST(write||!strcmp(argv[1],"verify"));int is_sql=!strcmp(argv[2],"sqlite");MUST(is_sql||!strcmp(argv[2],"plugin"));
 const char *root=argv[4];U n=number(argv[5]),w=number(argv[6]);MUST(n*w<=200000);if(write)empty_owned(root);
 Row *rows=calloc(n*w,sizeof *rows);Sample *m=calloc(n,sizeof *m);MUST(rows&&m);for(U j=0;j<n*w;j++)rows[j]=order(j+1);
 if(is_sql)sqlite_order(root,write,n,w,rows,m);else{Api api;void *lib=load_api(&api,argv[3]);if(write)plugin_write(api,root,n,w,rows,m);else plugin_verify(api,root,n*w,n);OK(dlclose(lib));}
 free(rows);free(m);return 0;
}
