/* Thin TLS stream shim for Prime Agent (Janet).
 *
 * Wraps an already-connected, non-blocking Janet socket stream in an OpenSSL
 * client session. Every operation is a small state machine driven by Janet's
 * event loop (edge-triggered), so a TLS read or write suspends only the
 * calling fiber and never blocks the loop. Crypto is OpenSSL's; nothing here
 * implements cryptography.
 *
 *   (tls/wrap stream host &opt verify)  -> tls   ; verify defaults to true
 *   (tls/read tls n &opt buf)           -> buffer, or nil at EOF
 *   (tls/write tls bytes)               -> nil
 *   (tls/close tls)                     -> nil
 *   (tls/sha256 bytes)                  -> the 32-byte digest, as a string
 *
 * The digest is OpenSSL's too: the self-update checks a release archive of
 * several megabytes against its published SHA-256 with it. So is the RSA
 * the Prime Agent Traces browser login's challenge takes (a fresh 2048-bit
 * key whose public half the server encrypts the issued API key to, with
 * RSA-OAEP over SHA-256):
 *
 *   (tls/rsa-keypair)                   -> [private-pem public-pem]
 *   (tls/rsa-oaep-decrypt private-pem ciphertext) -> the plaintext, as a string
 */
#include <janet.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <pthread.h>
#include <string.h>

typedef struct {
    JanetStream *stream;
    SSL *ssl;
    int closed;
} Tls;

/* Made on the first wrap of each kind, under ctx_lock: the daemon's
 * session threads load this shim into one process, so two first connects
 * could each make one (and leak it). */
static SSL_CTX *ctx_verify = NULL;
static SSL_CTX *ctx_noverify = NULL;
static pthread_mutex_t ctx_lock = PTHREAD_MUTEX_INITIALIZER;

static int tls_gc(void *p, size_t len) {
    (void) len;
    Tls *t = (Tls *) p;
    if (t->ssl) SSL_free(t->ssl);
    t->ssl = NULL;
    return 0;
}

static int tls_mark(void *p, size_t len) {
    (void) len;
    Tls *t = (Tls *) p;
    if (t->stream) janet_mark(janet_wrap_abstract(t->stream));
    return 0;
}

static const JanetAbstractType tls_type = {
    "tls/stream", tls_gc, tls_mark, JANET_ATEND_GCMARK
};

static SSL_CTX *get_ctx(int verify) {
    SSL_CTX **slot = verify ? &ctx_verify : &ctx_noverify;
    pthread_mutex_lock(&ctx_lock);
    if (!*slot) {
        SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
        if (ctx) {
            SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
            if (verify) {
                /* Honors SSL_CERT_FILE / SSL_CERT_DIR (process-wide by design). */
                SSL_CTX_set_default_verify_paths(ctx);
                SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
            } else {
                SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
            }
        }
        *slot = ctx;
    }
    SSL_CTX *ctx = *slot;
    pthread_mutex_unlock(&ctx_lock);
    /* Panics only once the lock is released (a panic longjmps). */
    if (!ctx) janet_panic("tls: SSL_CTX_new failed");
    return ctx;
}

static void panic_ssl(const char *what) {
    unsigned long e = ERR_get_error();
    char buf[256];
    if (e) {
        ERR_error_string_n(e, buf, sizeof buf);
        ERR_clear_error();
        janet_panicf("tls: %s: %s", what, buf);
    }
    janet_panicf("tls: %s failed", what);
}

static Janet cfun_wrap(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    JanetStream *stream = janet_getabstract(argv, 0, &janet_stream_type);
    const char *host = janet_getcstring(argv, 1);
    int verify = argc < 3 ? 1 : janet_truthy(argv[2]);
    Tls *t = janet_abstract(&tls_type, sizeof(Tls));
    t->stream = stream;
    t->closed = 0;
    t->ssl = SSL_new(get_ctx(verify));
    if (!t->ssl) panic_ssl("SSL_new");
    SSL_set_fd(t->ssl, (int) stream->handle);
    SSL_set_tlsext_host_name(t->ssl, host);
    if (verify) {
        X509_VERIFY_PARAM *param = SSL_get0_param(t->ssl);
        X509_VERIFY_PARAM_set_hostflags(param, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
        if (!X509_VERIFY_PARAM_set1_host(param, host, 0)) panic_ssl("set1_host");
    }
    SSL_set_connect_state(t->ssl);
    return janet_wrap_abstract(t);
}

/* One pending operation. */
enum { OP_READ, OP_WRITE };
typedef struct {
    Tls *tls;
    int op;
    JanetBuffer *buf;   /* read target */
    const uint8_t *data;/* write source (kept alive by `keep`) */
    Janet keep;
    int32_t len;
    int32_t done;
} TlsOp;

/* 0 = finished (result in *out), 1 = wait, -1 = error (message in *out). */
static int op_step(TlsOp *s, Janet *out) {
    for (;;) {
        int r;
        if (s->op == OP_READ) {
            janet_buffer_extra(s->buf, s->len);
            r = SSL_read(s->tls->ssl, s->buf->data + s->buf->count, s->len);
            if (r > 0) {
                s->buf->count += r;
                *out = janet_wrap_buffer(s->buf);
                return 0;
            }
        } else {
            if (s->done >= s->len) {
                *out = janet_wrap_nil();
                return 0;
            }
            r = SSL_write(s->tls->ssl, s->data + s->done, s->len - s->done);
            if (r > 0) {
                s->done += r;
                continue;
            }
        }
        int err = SSL_get_error(s->tls->ssl, r);
        switch (err) {
            case SSL_ERROR_WANT_READ:
            case SSL_ERROR_WANT_WRITE:
                return 1;
            case SSL_ERROR_ZERO_RETURN:
                *out = (s->op == OP_READ) ? janet_wrap_nil() : janet_cstringv("tls: peer closed");
                return s->op == OP_READ ? 0 : -1;
            case SSL_ERROR_SYSCALL:
                if (s->op == OP_READ && ERR_peek_error() == 0) {
                    /* Unclean EOF: treat as end of stream. */
                    *out = janet_wrap_nil();
                    return 0;
                }
                /* fallthrough */
            default: {
                unsigned long e = ERR_get_error();
                char msg[256];
                if (e) ERR_error_string_n(e, msg, sizeof msg);
                else snprintf(msg, sizeof msg, "ssl error %d", err);
                long vr = SSL_get_verify_result(s->tls->ssl);
                if (vr != X509_V_OK) {
                    *out = janet_wrap_string(janet_formatc("tls: %s (verify: %s)", msg,
                                                           X509_verify_cert_error_string(vr)));
                } else {
                    *out = janet_wrap_string(janet_formatc("tls: %s", msg));
                }
                ERR_clear_error();
                return -1;
            }
        }
    }
}

static void op_callback(JanetFiber *fiber, JanetAsyncEvent event) {
    TlsOp *s = (TlsOp *) fiber->ev_state;
    Janet out;
    switch (event) {
        case JANET_ASYNC_EVENT_MARK:
            if (s->buf) janet_mark(janet_wrap_buffer(s->buf));
            janet_mark(s->keep);
            janet_mark(janet_wrap_abstract(s->tls));
            return;
        case JANET_ASYNC_EVENT_CLOSE:
            janet_cancel(fiber, janet_cstringv("tls: stream closed"));
            janet_async_end(fiber);
            return;
        case JANET_ASYNC_EVENT_ERR:
        case JANET_ASYNC_EVENT_HUP:
        case JANET_ASYNC_EVENT_INIT:
        case JANET_ASYNC_EVENT_READ:
        case JANET_ASYNC_EVENT_WRITE: {
            int st = op_step(s, &out);
            if (st == 1) {
                if (event == JANET_ASYNC_EVENT_ERR || event == JANET_ASYNC_EVENT_HUP) {
                    janet_cancel(fiber, janet_cstringv("tls: connection lost"));
                    janet_async_end(fiber);
                }
                return;
            }
            if (st == 0) janet_schedule(fiber, out);
            else janet_cancel(fiber, out);
            janet_async_end(fiber);
            return;
        }
        default:
            return;
    }
}

static Tls *get_open(Janet *argv) {
    Tls *t = janet_getabstract(argv, 0, &tls_type);
    if (t->closed || !t->ssl) janet_panic("tls: stream is closed");
    return t;
}

static JANET_NO_RETURN void start(TlsOp *proto) {
    TlsOp *s = janet_malloc(sizeof(TlsOp));
    *s = *proto;
    janet_async_start(proto->tls->stream, JANET_ASYNC_LISTEN_BOTH, op_callback, s);
}

static Janet cfun_read(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    Tls *t = get_open(argv);
    int32_t n = janet_getinteger(argv, 1);
    if (n <= 0) janet_panic("tls: read size must be positive");
    JanetBuffer *buf = janet_optbuffer(argv, argc, 2, n);
    TlsOp s = { t, OP_READ, buf, NULL, janet_wrap_nil(), n, 0 };
    start(&s);
}

static Janet cfun_write(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    Tls *t = get_open(argv);
    JanetByteView v = janet_getbytes(argv, 1);
    TlsOp s = { t, OP_WRITE, NULL, v.bytes, argv[1], v.len, 0 };
    start(&s);
}

static Janet cfun_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Tls *t = janet_getabstract(argv, 0, &tls_type);
    if (!t->closed && t->ssl) {
        SSL_shutdown(t->ssl); /* best-effort close_notify; never waits */
        ERR_clear_error();
    }
    t->closed = 1;
    if (t->stream && !(t->stream->flags & JANET_STREAM_CLOSED)) janet_stream_close(t->stream);
    return janet_wrap_nil();
}

static Janet cfun_sha256(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView v = janet_getbytes(argv, 0);
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int len = 0;
    if (EVP_Digest(v.bytes, (size_t) v.len, digest, &len, EVP_sha256(), NULL) != 1) {
        janet_panic("tls/sha256: the digest failed");
    }
    return janet_stringv(digest, (int32_t) len);
}

/* The PEM text a BIO holds, as a Janet string; the BIO is freed. */
static Janet bio_string(BIO *bio) {
    char *data = NULL;
    long len = BIO_get_mem_data(bio, &data);
    Janet out = janet_stringv((const uint8_t *) data, (int32_t) len);
    BIO_free(bio);
    return out;
}

static Janet cfun_rsa_keypair(int32_t argc, Janet *argv) {
    (void) argv;
    janet_fixarity(argc, 0);
    EVP_PKEY *key = NULL;
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, NULL);
    int ok = ctx && EVP_PKEY_keygen_init(ctx) == 1 && EVP_PKEY_CTX_set_rsa_keygen_bits(ctx, 2048) == 1
             && EVP_PKEY_keygen(ctx, &key) == 1;
    EVP_PKEY_CTX_free(ctx);
    if (!ok) {
        ERR_clear_error();
        janet_panic("tls/rsa-keypair: key generation failed");
    }
    BIO *priv = BIO_new(BIO_s_mem());
    BIO *pub = BIO_new(BIO_s_mem());
    ok = priv && pub && PEM_write_bio_PrivateKey(priv, key, NULL, NULL, 0, NULL, NULL) == 1
         && PEM_write_bio_PUBKEY(pub, key) == 1;
    EVP_PKEY_free(key);
    if (!ok) {
        BIO_free(priv);
        BIO_free(pub);
        ERR_clear_error();
        janet_panic("tls/rsa-keypair: the key could not be written");
    }
    Janet pair[2] = { bio_string(priv), bio_string(pub) };
    return janet_wrap_tuple(janet_tuple_n(pair, 2));
}

static Janet cfun_rsa_oaep_decrypt(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    JanetByteView pem = janet_getbytes(argv, 0);
    JanetByteView cipher = janet_getbytes(argv, 1);
    BIO *bio = BIO_new_mem_buf(pem.bytes, (int) pem.len);
    EVP_PKEY *key = bio ? PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL) : NULL;
    BIO_free(bio);
    if (!key) {
        ERR_clear_error();
        janet_panic("tls/rsa-oaep-decrypt: not a private key");
    }
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new(key, NULL);
    size_t len = 0;
    int ok = ctx && EVP_PKEY_decrypt_init(ctx) == 1
             && EVP_PKEY_CTX_set_rsa_padding(ctx, RSA_PKCS1_OAEP_PADDING) == 1
             && EVP_PKEY_CTX_set_rsa_oaep_md(ctx, EVP_sha256()) == 1
             && EVP_PKEY_CTX_set_rsa_mgf1_md(ctx, EVP_sha256()) == 1
             && EVP_PKEY_decrypt(ctx, NULL, &len, cipher.bytes, (size_t) cipher.len) == 1;
    unsigned char *out = ok ? janet_smalloc(len ? len : 1) : NULL;
    ok = ok && EVP_PKEY_decrypt(ctx, out, &len, cipher.bytes, (size_t) cipher.len) == 1;
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(key);
    if (!ok) {
        if (out) janet_sfree(out);
        ERR_clear_error();
        janet_panic("tls/rsa-oaep-decrypt: the ciphertext could not be decrypted");
    }
    Janet text = janet_stringv(out, (int32_t) len);
    janet_sfree(out);
    return text;
}

static const JanetReg cfuns[] = {
    {"wrap", cfun_wrap, "(tls/wrap stream host &opt verify)\n\nStart a TLS client session over a connected socket stream."},
    {"read", cfun_read, "(tls/read tls n &opt buf)\n\nRead up to n decrypted bytes; nil at end of stream."},
    {"write", cfun_write, "(tls/write tls bytes)\n\nWrite all bytes."},
    {"close", cfun_close, "(tls/close tls)\n\nSend close_notify and close the underlying stream."},
    {"sha256", cfun_sha256, "(tls/sha256 bytes)\n\nThe SHA-256 digest of bytes (32 raw bytes)."},
    {"rsa-keypair", cfun_rsa_keypair, "(tls/rsa-keypair)\n\nA fresh 2048-bit RSA key: [private-pem public-pem] (PKCS#8, SPKI)."},
    {"rsa-oaep-decrypt", cfun_rsa_oaep_decrypt, "(tls/rsa-oaep-decrypt private-pem ciphertext)\n\nDecrypt RSA-OAEP (SHA-256, MGF1 SHA-256) ciphertext."},
    {NULL, NULL, NULL}
};

JANET_MODULE_ENTRY(JanetTable *env) {
    janet_cfuns(env, "tls", cfuns);
}
