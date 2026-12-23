// Native dispatcher for the embedded iOS JVM (KTD11/KTD23).
//
// Owns every thread that touches the VM: one runtime thread creates the VM
// and stays parked for the process lifetime, and each worker runs on its own
// attached thread. Dart never calls JNI on an isolate thread.
//
// Built with SRT_HAS_JVM=0 when the runtime archive has not been built; in
// that case every entry point reports SRT_ERR_NOT_LINKED.

#include "source_runtime_ios.h"

#include <stdlib.h>

#if SRT_HAS_JVM

#include <errno.h>
#include <inttypes.h>
#include <jni.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <os/log.h>
#include <mach-o/dyld.h>
#if !defined(__APPLE__)
#include <fcntl.h>
#include <unistd.h>
#endif

#define RUNTIME_STACK_BYTES (16u * 1024u * 1024u)
#define WORKER_STACK_BYTES (8u * 1024u * 1024u)
#define MAX_WORKER_QUEUE_BYTES (64u * 1024u * 1024u)
#define MAX_FRAME_BYTES (16u * 1024u * 1024u)

static _Atomic int32_t g_state = 0;
static _Atomic(srt_event_callback) g_callback = NULL;
static JavaVM *g_vm = NULL;
static _Atomic int64_t g_global_refs = 0;

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;

// In-VM worker channels.
typedef struct srt_worker {
  int64_t id;
  uint64_t token;  // per-worker unguessable capability token (non-zero)
  char *options;
  pthread_mutex_t mu;
  pthread_cond_t cv;
  uint8_t *buf;  // guarded by mu: queued input
  size_t head;
  size_t len;
  size_t cap;
  bool closed;   // guarded by mu: input closed
  int refs;      // guarded by g_mu
  struct srt_worker *next;
} srt_worker;

static srt_worker *g_workers = NULL;  // guarded by g_mu; running workers
static _Atomic int64_t g_worker_count = 0;
static _Atomic(srt_stream_callback) g_stream_callback = NULL;

static jclass g_natives_cls;  // unisource/tachi/ios/IosNatives
static jmethodID g_object_to_string;

typedef struct {
  char *java_home;
  char **options;
  int32_t option_count;
} start_args;

// ---------------------------------------------------------------------------
// Utilities

static uint64_t now_ns(void) {
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static char *dup_str(const char *s) {
  if (s == NULL) return NULL;
  size_t n = strlen(s) + 1;
  char *d = malloc(n);
  if (d != NULL) memcpy(d, s, n);
  return d;
}

typedef struct {
  char *data;
  size_t len;
  size_t cap;
} sbuf;

static void sb_append(sbuf *b, const char *s, size_t n) {
  if (n > SIZE_MAX - b->len - 1) return;
  size_t needed = b->len + n + 1;
  if (needed > b->cap) {
    size_t cap = b->cap ? b->cap : 256;
    while (cap < needed) {
      if (cap > SIZE_MAX / 2) {
        cap = needed;
        break;
      }
      cap *= 2;
    }
    char *d = realloc(b->data, cap);
    if (d == NULL) return;
    b->data = d;
    b->cap = cap;
  }
  memcpy(b->data + b->len, s, n);
  b->len += n;
  b->data[b->len] = '\0';
}

static void sb_printf(sbuf *b, const char *fmt, ...) {
  char tmp[512];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(tmp, sizeof tmp, fmt, ap);
  va_end(ap);
  if (n > 0) sb_append(b, tmp, (size_t)(n < (int)sizeof tmp ? n : (int)sizeof tmp - 1));
}

static void emit(int64_t job_id, int32_t status, sbuf *payload) {
  char *data = payload->data ? payload->data : dup_str("{}");
  payload->data = NULL;
  srt_event_callback cb = atomic_load(&g_callback);
  if (cb != NULL) {
    cb(job_id, status, data);
  } else {
    free(data);
  }
}

static jobject new_global(JNIEnv *env, jobject local) {
  jobject g = (*env)->NewGlobalRef(env, local);
  if (g != NULL) atomic_fetch_add(&g_global_refs, 1);
  return g;
}

static void delete_global(JNIEnv *env, jobject g) {
  if (g == NULL) return;
  (*env)->DeleteGlobalRef(env, g);
  atomic_fetch_sub(&g_global_refs, 1);
}

// Describes and clears the pending exception. Returns a heap string.
static char *take_exception(JNIEnv *env) {
  jthrowable exc = (*env)->ExceptionOccurred(env);
  if (exc == NULL) return NULL;
  (*env)->ExceptionClear(env);
  char *out = NULL;
  if (g_object_to_string != NULL) {
    jstring s = (jstring)(*env)->CallObjectMethod(env, exc, g_object_to_string);
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
    } else if (s != NULL) {
      const char *utf = (*env)->GetStringUTFChars(env, s, NULL);
      if (utf != NULL) {
        out = dup_str(utf);
        (*env)->ReleaseStringUTFChars(env, s, utf);
      }
      (*env)->DeleteLocalRef(env, s);
    }
  }
  (*env)->DeleteLocalRef(env, exc);
  return out ? out : dup_str("<exception>");
}

static jclass find_global_class(JNIEnv *env, const char *name) {
  jclass local = (*env)->FindClass(env, name);
  if (local == NULL) {
    (*env)->ExceptionClear(env);
    return NULL;
  }
  jclass g = (jclass)new_global(env, local);
  (*env)->DeleteLocalRef(env, local);
  return g;
}

// ---------------------------------------------------------------------------
// Worker natives (registered on unisource.tachi.ios.IosNatives)

static srt_worker *worker_get(int64_t id) {
  pthread_mutex_lock(&g_mu);
  srt_worker *w = g_workers;
  while (w != NULL && w->id != id) w = w->next;
  if (w != NULL) w->refs++;
  pthread_mutex_unlock(&g_mu);
  return w;
}

static void worker_free(srt_worker *w) {
  pthread_mutex_destroy(&w->mu);
  pthread_cond_destroy(&w->cv);
  free(w->buf);
  free(w->options);
  free(w);
}

static void worker_put(srt_worker *w) {
  pthread_mutex_lock(&g_mu);
  bool last = --w->refs == 0;
  pthread_mutex_unlock(&g_mu);
  if (last) worker_free(w);
}

static void worker_close(srt_worker *w) {
  pthread_mutex_lock(&w->mu);
  w->closed = true;
  pthread_cond_broadcast(&w->cv);
  pthread_mutex_unlock(&w->mu);
}

static void emit_stream(int64_t worker, int32_t stream, const uint8_t *data, int64_t length) {
  srt_stream_callback cb = atomic_load(&g_stream_callback);
  if (cb == NULL) return;
  uint8_t *copy = NULL;
  if (data != NULL && length > 0) {
    copy = malloc((size_t)length);
    if (copy == NULL) return;
    memcpy(copy, data, (size_t)length);
  }
  cb(worker, stream, copy, length);
}

static bool generate_worker_token(uint64_t *out) {
  uint64_t tok = 0;
  for (int tries = 0; tries < 8 && tok == 0; tries++) {
#if defined(__APPLE__)
    arc4random_buf(&tok, sizeof tok);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd < 0) return false;
    size_t got = 0;
    while (got < sizeof tok) {
      ssize_t n = read(fd, ((uint8_t *)&tok) + got, sizeof tok - got);
      if (n <= 0) {
        if (n < 0 && errno == EINTR) continue;
        close(fd);
        return false;
      }
      got += (size_t)n;
    }
    close(fd);
#endif
  }
  if (tok == 0) return false;
  *out = tok;
  return true;
}

static jint JNICALL natives_read(JNIEnv *env, jclass cls, jlong worker, jlong token, jbyteArray buffer, jint offset,
                                 jint length) {
  (void)cls;
  if (token == 0 || buffer == NULL || offset < 0 || length < 0) return -1;
  jsize array_len = (*env)->GetArrayLength(env, buffer);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return -1;
  }
  if (offset > array_len || length > array_len - offset) return -1;
  if (length == 0) return 0;
  srt_worker *w = worker_get(worker);
  if (w == NULL) return -1;
  if (w->token == 0 || w->token != (uint64_t)token) {
    worker_put(w);
    return -1;
  }
  jint n = -1;
  pthread_mutex_lock(&w->mu);
  while (w->len == 0 && !w->closed) pthread_cond_wait(&w->cv, &w->mu);
  if (w->len > 0) {
    n = (jint)(w->len < (size_t)length ? w->len : (size_t)length);
    (*env)->SetByteArrayRegion(env, buffer, offset, n, (const jbyte *)(w->buf + w->head));
    if ((*env)->ExceptionCheck(env)) {
      n = -1;
    } else {
      w->head += (size_t)n;
      w->len -= (size_t)n;
      if (w->len == 0) w->head = 0;
    }
  }
  pthread_mutex_unlock(&w->mu);
  worker_put(w);
  return n;
}

static void JNICALL natives_write(JNIEnv *env, jclass cls, jlong worker, jlong token, jint stream, jbyteArray buffer,
                                  jint offset, jint length) {
  (void)cls;
  if (token == 0 || buffer == NULL) return;
  if (stream != SRT_STREAM_STDOUT && stream != SRT_STREAM_STDERR) return;
  if (offset < 0 || length <= 0 || (uint32_t)length > MAX_FRAME_BYTES) return;
  jsize array_len = (*env)->GetArrayLength(env, buffer);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return;
  }
  if (offset > array_len || length > array_len - offset) return;
  srt_worker *w = worker_get(worker);
  if (w == NULL) return;
  if (w->token == 0 || w->token != (uint64_t)token) {
    worker_put(w);
    return;
  }
  uint8_t *tmp = malloc((size_t)length);
  if (tmp == NULL) {
    worker_put(w);
    return;
  }
  (*env)->GetByteArrayRegion(env, buffer, offset, length, (jbyte *)tmp);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    free(tmp);
    worker_put(w);
    return;
  }
  srt_stream_callback cb = atomic_load(&g_stream_callback);
  if (cb != NULL) {
    cb(worker, stream, tmp, length);  // ownership passes to the receiver
  } else {
    free(tmp);
  }
  worker_put(w);
}

static void register_worker_natives(JNIEnv *env) {
  g_natives_cls = find_global_class(env, "unisource/tachi/ios/IosNatives");
  if (g_natives_cls == NULL) return;
  JNINativeMethod methods[] = {
      {"read", "(JJ[BII)I", (void *)natives_read},
      {"write", "(JJI[BII)V", (void *)natives_write},
  };
  if ((*env)->RegisterNatives(env, g_natives_cls, methods, 2) != JNI_OK) {
    (*env)->ExceptionClear(env);
    delete_global(env, g_natives_cls);
    g_natives_cls = NULL;
  }
}

// ---------------------------------------------------------------------------
// VM output hooks: HotSpot's console output goes to os_log (subsystem
// com.aokazenozomi.unisource.sourceruntime) so start-up failures are diagnosable on a
// device, where stdout/stderr are not collected.

static os_log_t vm_log(void) {
  static os_log_t log;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ log = os_log_create("com.aokazenozomi.unisource.sourceruntime", "vm"); });
  return log;
}

static jint JNICALL vm_vfprintf(FILE *stream, const char *format, va_list args) {
  (void)stream;
  char line[1024];
  int n = vsnprintf(line, sizeof line, format, args);
  os_log(vm_log(), "%{public}s", line);
  return n;
}

static void JNICALL vm_exit(jint code) {
  os_log_error(vm_log(), "VM requested process exit with code %d", (int)code);
}

static void JNICALL vm_abort(void) {
  os_log_fault(vm_log(), "VM aborted");
}

// ---------------------------------------------------------------------------
// Runtime start

static void free_start_args(start_args *sa) {
  if (sa == NULL) return;
  if (sa->options != NULL) {
    for (int32_t i = 0; i < sa->option_count; i++) free(sa->options[i]);
    free(sa->options);
  }
  free(sa->java_home);
  free(sa);
}

static void *runtime_main(void *arg) {
  start_args *sa = arg;
  sbuf payload = {0};
  uint64_t t0 = now_ns();
  setenv("JAVA_HOME", sa->java_home, 1);

  JavaVMOption *opts = calloc((size_t)sa->option_count + 3, sizeof(JavaVMOption));
  if (opts == NULL) {
    free_start_args(sa);
    atomic_store(&g_state, 3);
    sb_printf(&payload, "{\"error\":\"out of memory\"}");
    emit(0, SRT_STATUS_RUNTIME_ERROR, &payload);
    return NULL;
  }
  for (int32_t i = 0; i < sa->option_count; i++) {
    opts[i].optionString = sa->options[i];
  }
  opts[sa->option_count + 0] = (JavaVMOption){"vfprintf", (void *)vm_vfprintf};
  opts[sa->option_count + 1] = (JavaVMOption){"exit", (void *)vm_exit};
  opts[sa->option_count + 2] = (JavaVMOption){"abort", (void *)vm_abort};
  os_log(vm_log(), "creating VM, JAVA_HOME=%{public}s", sa->java_home);
  JavaVMInitArgs vm_args = {
      .version = JNI_VERSION_21,
      .nOptions = sa->option_count + 3,
      .options = opts,
      .ignoreUnrecognized = JNI_FALSE,
  };
  JNIEnv *env = NULL;
  jint rc = JNI_CreateJavaVM(&g_vm, (void **)&env, &vm_args);
  uint64_t created_ns = now_ns();
  free(opts);
  free_start_args(sa);

  if (rc != JNI_OK) {
    atomic_store(&g_state, 3);
    sb_printf(&payload, "{\"error\":\"JNI_CreateJavaVM failed\",\"code\":%d}", (int)rc);
    emit(0, SRT_STATUS_RUNTIME_ERROR, &payload);
    return NULL;
  }

  jclass object_cls = (*env)->FindClass(env, "java/lang/Object");
  if (object_cls != NULL) {
    g_object_to_string = (*env)->GetMethodID(env, object_cls, "toString", "()Ljava/lang/String;");
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
      g_object_to_string = NULL;
    }
    (*env)->DeleteLocalRef(env, object_cls);
  } else {
    (*env)->ExceptionClear(env);
  }

  register_worker_natives(env);

  atomic_store(&g_state, 2);
  sb_printf(&payload, "{\"createVmMs\":%.3f}", (double)(created_ns - t0) / 1e6);
  emit(0, SRT_STATUS_OK, &payload);

  // Keep the VM's primordial thread parked for the process lifetime.
  pthread_mutex_lock(&g_mu);
  for (;;) pthread_cond_wait(&g_cv, &g_mu);
  return NULL;
}

static int spawn(void *(*fn)(void *), void *arg, size_t stack) {
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, stack);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_t t;
  int rc = pthread_create(&t, &attr, fn, arg);
  pthread_attr_destroy(&attr);
  return rc;
}

// ---------------------------------------------------------------------------
// Public API

int32_t srt_runtime_linked(void) { return 1; }

int32_t srt_runtime_state(void) { return atomic_load(&g_state); }

int32_t srt_runtime_start(const char *java_home, const char *const *options, int32_t option_count,
                          srt_event_callback callback) {
  if (java_home == NULL || option_count < 0 || (option_count > 0 && options == NULL)) return SRT_ERR_ARGUMENT;
  int32_t expected = 0;
  if (!atomic_compare_exchange_strong(&g_state, &expected, 1)) return SRT_ERR_STATE;
  atomic_store(&g_callback, callback);
  start_args *sa = calloc(1, sizeof *sa);
  if (sa == NULL) {
    atomic_store(&g_state, 0);
    return SRT_ERR_THREAD;
  }
  sa->java_home = dup_str(java_home);
  sa->option_count = option_count;
  sa->options = calloc((size_t)(option_count > 0 ? option_count : 1), sizeof(char *));
  if (sa->java_home == NULL || sa->options == NULL) {
    free_start_args(sa);
    atomic_store(&g_state, 0);
    return SRT_ERR_THREAD;
  }
  for (int32_t i = 0; i < option_count; i++) {
    if (options[i] == NULL) {
      free_start_args(sa);
      atomic_store(&g_state, 0);
      return SRT_ERR_ARGUMENT;
    }
    sa->options[i] = dup_str(options[i]);
    if (sa->options[i] == NULL) {
      free_start_args(sa);
      atomic_store(&g_state, 0);
      return SRT_ERR_THREAD;
    }
  }
  if (spawn(runtime_main, sa, RUNTIME_STACK_BYTES) != 0) {
    free_start_args(sa);
    atomic_store(&g_state, 3);
    return SRT_ERR_THREAD;
  }
  return SRT_OK;
}

int64_t srt_global_ref_count(void) { return atomic_load(&g_global_refs); }

// ---------------------------------------------------------------------------
// U9 worker channel API

static void *worker_main(void *arg) {
  srt_worker *w = arg;
  JNIEnv *env = NULL;
  char thread_name[48];
  snprintf(thread_name, sizeof thread_name, "srt-worker-%" PRId64, w->id);
  JavaVMAttachArgs attach = {JNI_VERSION_21, thread_name, NULL};
  jint code = 70;
  if ((*g_vm)->AttachCurrentThreadAsDaemon(g_vm, (void **)&env, &attach) == JNI_OK) {
    jclass cls = (*env)->FindClass(env, "unisource/tachi/ios/IosWorkerHost");
    jmethodID run = cls == NULL ? NULL : (*env)->GetStaticMethodID(env, cls, "run", "(JJLjava/lang/String;)I");
    char *error = NULL;
    if (run == NULL) {
      error = take_exception(env);
    } else {
      jstring opts = (*env)->NewStringUTF(env, w->options ? w->options : "");
      if (opts == NULL) {
        error = take_exception(env);
        if (error == NULL) error = dup_str("NewStringUTF failed");
        code = 70;
      } else {
        code = (*env)->CallStaticIntMethod(env, cls, run, (jlong)w->id, (jlong)w->token, opts);
        error = take_exception(env);
        if (error != NULL) code = 70;
        (*env)->DeleteLocalRef(env, opts);
      }
    }
    if (cls != NULL) (*env)->DeleteLocalRef(env, cls);
    if (error != NULL) {
      sbuf line = {0};
      sb_printf(&line, "[srt] worker %" PRId64 " failed: ", w->id);
      sb_append(&line, error, strlen(error));
      sb_append(&line, "\n", 1);
      if (line.data != NULL) {
        emit_stream(w->id, SRT_STREAM_STDERR, (const uint8_t *)line.data, (int64_t)line.len);
        free(line.data);
      }
      free(error);
    }
    (*g_vm)->DetachCurrentThread(g_vm);
  } else {
    static const char msg[] = "[srt] AttachCurrentThread failed for a worker\n";
    emit_stream(w->id, SRT_STREAM_STDERR, (const uint8_t *)msg, (int64_t)(sizeof msg - 1));
  }
  int64_t id = w->id;
  worker_close(w);
  pthread_mutex_lock(&g_mu);
  for (srt_worker **p = &g_workers; *p != NULL; p = &(*p)->next) {
    if (*p == w) {
      *p = w->next;
      w->refs--;  // the list's reference
      break;
    }
  }
  pthread_mutex_unlock(&g_mu);
  atomic_fetch_sub(&g_worker_count, 1);
  worker_put(w);  // the thread's reference
  emit_stream(id, SRT_STREAM_EXIT, NULL, code);
  return NULL;
}

int32_t srt_worker_set_callback(srt_stream_callback callback) {
  if (callback == NULL) return SRT_ERR_ARGUMENT;
  atomic_store(&g_stream_callback, callback);
  return SRT_OK;
}

int32_t srt_worker_start(int64_t worker_id, const char *options) {
  if (atomic_load(&g_state) != 2) return SRT_ERR_STATE;
  if (worker_id <= 0 || options == NULL || atomic_load(&g_stream_callback) == NULL) return SRT_ERR_ARGUMENT;
  if (g_natives_cls == NULL) return SRT_ERR_STATE;  // worker host not on the class path
  srt_worker *w = calloc(1, sizeof *w);
  if (w == NULL) return SRT_ERR_THREAD;
  if (!generate_worker_token(&w->token)) {
    free(w);
    return SRT_ERR_THREAD;
  }
  w->id = worker_id;
  w->options = dup_str(options);
  if (w->options == NULL) {
    free(w);
    return SRT_ERR_THREAD;
  }
  w->refs = 2;  // the list and the worker thread
  pthread_mutex_init(&w->mu, NULL);
  pthread_cond_init(&w->cv, NULL);
  pthread_mutex_lock(&g_mu);
  for (srt_worker *cur = g_workers; cur != NULL; cur = cur->next) {
    if (cur->id == worker_id) {
      pthread_mutex_unlock(&g_mu);
      worker_free(w);
      return SRT_ERR_ARGUMENT;
    }
  }
  w->next = g_workers;
  g_workers = w;
  pthread_mutex_unlock(&g_mu);
  atomic_fetch_add(&g_worker_count, 1);
  if (spawn(worker_main, w, WORKER_STACK_BYTES) != 0) {
    worker_close(w);
    pthread_mutex_lock(&g_mu);
    for (srt_worker **p = &g_workers; *p != NULL; p = &(*p)->next) {
      if (*p == w) {
        *p = w->next;
        w->refs--;  // the list's reference
        break;
      }
    }
    pthread_mutex_unlock(&g_mu);
    atomic_fetch_sub(&g_worker_count, 1);
    worker_put(w);  // the thread's reference; frees only when no concurrent caller holds w
    return SRT_ERR_THREAD;
  }
  return SRT_OK;
}

int32_t srt_worker_write(int64_t worker_id, const uint8_t *data, int64_t length) {
  if (length < 0 || (length > 0 && data == NULL)) return SRT_ERR_ARGUMENT;
  if ((uint64_t)length > MAX_WORKER_QUEUE_BYTES) return SRT_ERR_ARGUMENT;
  srt_worker *w = worker_get(worker_id);
  if (w == NULL) return SRT_ERR_STATE;
  int32_t rc = SRT_OK;
  pthread_mutex_lock(&w->mu);
  if (w->closed) {
    rc = SRT_ERR_STATE;
  } else if (length > 0) {
    size_t add = (size_t)length;
    if (w->len > MAX_WORKER_QUEUE_BYTES - add) {
      rc = SRT_ERR_ARGUMENT;
    } else {
      if (w->head > 0 && w->head + w->len + add > w->cap) {
        memmove(w->buf, w->buf + w->head, w->len);
        w->head = 0;
      }
      size_t needed = w->head + w->len + add;
      if (needed > w->cap) {
        size_t cap = w->cap ? w->cap : 4096;
        while (cap < needed) {
          if (cap > SIZE_MAX / 2) {
            cap = needed;
            break;
          }
          cap *= 2;
        }
        if (cap > MAX_WORKER_QUEUE_BYTES) cap = MAX_WORKER_QUEUE_BYTES;
        uint8_t *nb = realloc(w->buf, cap);
        if (nb == NULL) {
          rc = SRT_ERR_THREAD;
        } else {
          w->buf = nb;
          w->cap = cap;
        }
      }
      if (rc == SRT_OK) {
        memcpy(w->buf + w->head + w->len, data, add);
        w->len += add;
        pthread_cond_broadcast(&w->cv);
      }
    }
  }
  pthread_mutex_unlock(&w->mu);
  worker_put(w);
  return rc;
}

int32_t srt_worker_close_input(int64_t worker_id) {
  srt_worker *w = worker_get(worker_id);
  if (w == NULL) return SRT_ERR_STATE;
  worker_close(w);
  worker_put(w);
  return SRT_OK;
}

int32_t srt_worker_kill(int64_t worker_id) {
  return srt_worker_close_input(worker_id);
}

int64_t srt_worker_count(void) { return atomic_load(&g_worker_count); }

int64_t srt_loaded_image_count(void) { return (int64_t)_dyld_image_count(); }

#else  // !SRT_HAS_JVM

int32_t srt_runtime_linked(void) { return 0; }
int32_t srt_runtime_state(void) { return 0; }
int32_t srt_runtime_start(const char *java_home, const char *const *options, int32_t option_count,
                          srt_event_callback callback) {
  (void)java_home; (void)options; (void)option_count; (void)callback;
  return SRT_ERR_NOT_LINKED;
}
int64_t srt_global_ref_count(void) { return 0; }
int32_t srt_worker_set_callback(srt_stream_callback callback) { (void)callback; return SRT_ERR_NOT_LINKED; }
int32_t srt_worker_start(int64_t worker_id, const char *options) {
  (void)worker_id; (void)options;
  return SRT_ERR_NOT_LINKED;
}
int32_t srt_worker_write(int64_t worker_id, const uint8_t *data, int64_t length) {
  (void)worker_id; (void)data; (void)length;
  return SRT_ERR_NOT_LINKED;
}
int32_t srt_worker_close_input(int64_t worker_id) { (void)worker_id; return SRT_ERR_NOT_LINKED; }
int32_t srt_worker_kill(int64_t worker_id) { (void)worker_id; return SRT_ERR_NOT_LINKED; }
int64_t srt_worker_count(void) { return 0; }
int64_t srt_loaded_image_count(void) { return 0; }

#endif  // SRT_HAS_JVM

void srt_free(void *pointer) { free(pointer); }
