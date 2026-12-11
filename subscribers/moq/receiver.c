#include <moq/picoquic_threaded.h>
#include <moq/session.h>
#include <moq/types.h>

/* picoquic's binary log is in libpicoquic-core; its header is not installed. */
#include <picoquic_set_binlog.h>

#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "log.h"
#include "media_sink.h"
#include "session_flow.h"

#define MAX_CONNECTIONS       4
/*
 * picoquic closes a connection past its cap without telling the receiver, so
 * the transport cap sits above the session slots: a connection that finds
 * every slot busy still reaches the receiver, which logs why and closes it.
 */
#define SPARE_CONNECTIONS     4
#define MAX_ALPN_ENTRIES      4
#define ALPN_BUFFER_SIZE      128
#define DEFAULT_LISTEN_PORT   "4443"
#define DEFAULT_CATALOG_TRACK "catalog"
#define DEFAULT_TLS_CERT      "/tls/cert.pem"
#define DEFAULT_TLS_KEY       "/tls/key.pem"
#define DEFAULT_ALPN          "moqt-18,moqt-16"
#define IDLE_TIMEOUT_MS       60000
#define POLL_INTERVAL_NS      200000000L

/* MoQT session termination codes (draft-ietf-moq-transport-16 13.4.1). */
#define CLOSE_NO_ERROR        0x0
#define CLOSE_INTERNAL_ERROR  0x1

typedef struct {
    moq_pq_threaded_conn_t *conn;
    SessionFlow            *flow;
    uint64_t                session_number;
    bool                    seen;
    bool                    closing;
} ConnectionSlot;

typedef struct {
    MediaSink      sink;
    const char    *catalog_track;
    uint64_t       sessions_attached;
    ConnectionSlot slots[MAX_CONNECTIONS];
} Receiver;

static volatile sig_atomic_t running = 1;

static void on_signal(int signum)
{
    (void)signum;
    running = 0;
}

static const char *env_or(const char *name, const char *fallback)
{
    const char *value = getenv(name);

    return (value && *value) ? value : fallback;
}

static bool is_readable(const char *path)
{
    FILE *file = fopen(path, "r");

    if (!file)
        return false;
    fclose(file);
    return true;
}

static bool is_writable_directory(const char *path)
{
    return access(path, W_OK | X_OK) == 0;
}

/*
 * Runs in moq_pq_threaded_create before any connection exists, so every
 * connection gets its own <initial-cid>.<n>.server.log. picoquic logs only the
 * first 100 packets of a connection unless the log level is raised, and the
 * point is the whole run. picolog_t converts a log to qlog offline.
 */
static int enable_binary_log(picoquic_quic_t *quic, void *ctx)
{
    const char *directory = ctx;

    if (picoquic_set_binlog(quic, directory) != 0) {
        log_error("cannot start the picoquic binary log in %s\n", directory);
        return -1;
    }
    picoquic_set_log_level(quic, 1);
    picoquic_use_unique_log_names(quic, 1);
    return 0;
}

/* MOQ_BINLOG_DIR (unset by default) turns on picoquic's binary log. */
static bool configure_binary_log(moq_pq_threaded_cfg_t *cfg)
{
    const char *directory = getenv("MOQ_BINLOG_DIR");

    if (!directory || !*directory)
        return true;

    if (!is_writable_directory(directory)) {
        log_error("MOQ_BINLOG_DIR (%s) is not a writable directory\n",
                  directory);
        return false;
    }

    cfg->configure_quic     = enable_binary_log;
    cfg->configure_quic_ctx = (void *)directory;
    log_info("picoquic binary log in %s\n", directory);
    return true;
}

static bool parse_port(const char *text, int *out)
{
    char *end = NULL;
    long  value;

    errno = 0;
    value = strtol(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0')
        return false;
    if (value < 1 || value > 65535)
        return false;

    *out = (int)value;
    return true;
}

/*
 * Splits MOQ_ALPN in place. The offered set decides the negotiated draft: the
 * server takes the first client-offered entry present here, so dropping a
 * draft from the list is the only way to refuse it.
 */
static size_t split_alpn(char *buffer, const char **entries, size_t max)
{
    size_t count = 0;
    char  *cursor = buffer;

    while (*cursor && count < max) {
        char *comma = strchr(cursor, ',');

        if (comma)
            *comma = '\0';
        if (*cursor)
            entries[count++] = cursor;
        if (!comma)
            break;
        cursor = comma + 1;
    }

    return count;
}

/* The transport closes it once the current lane pump returns. */
static void close_connection(moq_pq_threaded_conn_t *conn, uint64_t code)
{
    if (moq_pq_threaded_conn_close(conn, code) != MOQ_OK)
        log_warn("cannot close connection (code=0x%" PRIx64 ")\n", code);
}

static SessionFlow *attach_connection(Receiver *receiver,
                                      moq_pq_threaded_t *facade,
                                      moq_pq_threaded_conn_t *conn)
{
    moq_session_t *session;

    for (size_t i = 0; i < MAX_CONNECTIONS; i++) {
        if (receiver->slots[i].conn == conn) {
            receiver->slots[i].seen = true;
            return receiver->slots[i].flow;
        }
    }

    session = moq_pq_threaded_conn_session(conn);
    if (!session) {
        log_warn("rejecting publisher connection: it has no MoQ session\n");
        close_connection(conn, CLOSE_INTERNAL_ERROR);
        return NULL;
    }

    for (size_t i = 0; i < MAX_CONNECTIONS; i++) {
        SessionFlow *flow;

        if (receiver->slots[i].conn)
            continue;

        flow = session_flow_create(session, &receiver->sink,
                                   receiver->catalog_track);
        if (!flow) {
            log_warn("rejecting publisher connection: "
                     "cannot allocate its session state\n");
            close_connection(conn, CLOSE_INTERNAL_ERROR);
            return NULL;
        }

        receiver->slots[i].conn           = conn;
        receiver->slots[i].flow           = flow;
        receiver->slots[i].session_number = ++receiver->sessions_attached;
        receiver->slots[i].seen           = true;
        receiver->slots[i].closing        = false;
        log_info("publisher connected (session %" PRIu64 ", moqt draft-%d)\n",
                 receiver->slots[i].session_number,
                 (int)moq_pq_threaded_negotiated_version(facade));
        return flow;
    }

    log_warn("rejecting publisher connection: all %d session slots are busy\n",
             MAX_CONNECTIONS);
    close_connection(conn, CLOSE_INTERNAL_ERROR);
    return NULL;
}

/* A connection the adapter stopped reporting has gone; drop its state. */
static void release_stale_connections(Receiver *receiver)
{
    for (size_t i = 0; i < MAX_CONNECTIONS; i++) {
        if (!receiver->slots[i].conn || receiver->slots[i].seen)
            continue;

        log_info("publisher disconnected (session %" PRIu64 ")\n",
                 receiver->slots[i].session_number);
        session_flow_destroy(receiver->slots[i].flow);
        receiver->slots[i].conn    = NULL;
        receiver->slots[i].flow    = NULL;
        receiver->slots[i].closing = false;
    }
}

static const ConnectionSlot *find_newer_session(const Receiver *receiver,
                                                const ConnectionSlot *older)
{
    for (size_t i = 0; i < MAX_CONNECTIONS; i++) {
        const ConnectionSlot *newer = &receiver->slots[i];

        if (newer->conn && !newer->closing &&
            newer->session_number > older->session_number &&
            session_flow_same_namespace(older->flow, newer->flow))
            return newer;
    }

    return NULL;
}

/*
 * A publisher that reconnects opens a new session and does not always close
 * the old one, which then holds a slot (and keeps delivering its queue) until
 * the idle timeout. Sessions that announced the same namespace are the same
 * publisher, so only the newest is kept. Runs after the stale slots are
 * released: every slot left was seen in this pump, as closing requires.
 */
static void close_superseded_sessions(Receiver *receiver)
{
    for (size_t i = 0; i < MAX_CONNECTIONS; i++) {
        ConnectionSlot       *older = &receiver->slots[i];
        const ConnectionSlot *newer;

        if (!older->conn || older->closing)
            continue;

        newer = find_newer_session(receiver, older);
        if (!newer)
            continue;

        log_info("closing publisher session %" PRIu64 ": session %" PRIu64
                 " announced the same namespace\n",
                 older->session_number, newer->session_number);
        close_connection(older->conn, CLOSE_NO_ERROR);
        older->closing = true;
    }
}

static int on_lane_pump(moq_pq_threaded_t *facade,
                        moq_pq_threaded_lane_t *lane, uint64_t now_us,
                        void *user)
{
    Receiver *receiver = user;

    for (size_t i = 0; i < MAX_CONNECTIONS; i++)
        receiver->slots[i].seen = false;

    for (moq_pq_threaded_conn_t *conn =
             moq_pq_threaded_lane_next_conn(lane, NULL);
         conn != NULL;
         conn = moq_pq_threaded_lane_next_conn(lane, conn)) {
        SessionFlow *flow = attach_connection(receiver, facade, conn);

        if (flow)
            session_flow_pump(flow, now_us);
    }

    release_stale_connections(receiver);
    close_superseded_sessions(receiver);
    return 0;
}

static bool configure(moq_pq_threaded_cfg_t *cfg, Receiver *receiver,
                      char *alpn_buffer, size_t alpn_buffer_size,
                      const char **alpn_list)
{
    snprintf(alpn_buffer, alpn_buffer_size, "%s", env_or("MOQ_ALPN",
                                                         DEFAULT_ALPN));

    moq_pq_threaded_cfg_init_sized(cfg, sizeof(*cfg));
    cfg->alloc                    = moq_alloc_default();
    cfg->perspective              = MOQ_PERSPECTIVE_SERVER;
    cfg->cert_path                = env_or("MOQ_TLS_CERT", DEFAULT_TLS_CERT);
    cfg->key_path                 = env_or("MOQ_TLS_KEY", DEFAULT_TLS_KEY);
    cfg->send_request_capacity    = true;
    cfg->initial_request_capacity = 64;
    cfg->alpn_list                = alpn_list;
    cfg->alpn_count               = split_alpn(alpn_buffer, alpn_list,
                                               MAX_ALPN_ENTRIES);
    cfg->max_connections          = MAX_CONNECTIONS + SPARE_CONNECTIONS;
    cfg->idle_timeout_ms          = IDLE_TIMEOUT_MS;
    cfg->on_lane_pump             = on_lane_pump;
    cfg->on_lane_pump_ctx         = receiver;

    if (!parse_port(env_or("MOQ_LISTEN_PORT", DEFAULT_LISTEN_PORT),
                    &cfg->port)) {
        log_error("MOQ_LISTEN_PORT must be a port number in 1..65535\n");
        return false;
    }

    /*
     * picoquic reports a missing or unreadable server certificate as a
     * generic setup failure, so check it here to keep the message useful.
     */
    if (!is_readable(cfg->cert_path) || !is_readable(cfg->key_path)) {
        log_error("cannot read TLS certificate (%s) or key (%s); "
                  "set MOQ_TLS_CERT and MOQ_TLS_KEY\n",
                  cfg->cert_path, cfg->key_path);
        return false;
    }

    return configure_binary_log(cfg);
}

int main(void)
{
    static Receiver receiver;

    moq_pq_threaded_cfg_t cfg;
    moq_pq_threaded_t    *facade = NULL;
    struct timespec       interval = {0, POLL_INTERVAL_NS};
    char                  alpn_buffer[ALPN_BUFFER_SIZE];
    const char           *alpn_list[MAX_ALPN_ENTRIES];
    moq_result_t          rc;
    int                   status = 1;

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    receiver.catalog_track = env_or("MOQ_CATALOG_TRACK", DEFAULT_CATALOG_TRACK);
    media_sink_open(&receiver.sink);

    if (!configure(&cfg, &receiver, alpn_buffer, sizeof(alpn_buffer),
                   alpn_list))
        goto out;

    rc = moq_pq_threaded_create(&cfg, &facade);
    if (rc != MOQ_OK) {
        log_error("cannot listen on port %d: %s\n", cfg.port,
                  moq_strerror(rc));
        goto out;
    }

    log_info("listening on %d (alpn=%s)\n", cfg.port,
             env_or("MOQ_ALPN", DEFAULT_ALPN));

    while (running && !moq_pq_threaded_is_fatal(facade))
        nanosleep(&interval, NULL);

    if (moq_pq_threaded_is_fatal(facade))
        log_error("transport failed: %" PRIu64 "\n",
                  moq_pq_threaded_fatal_code(facade));
    else
        status = 0;

    moq_pq_threaded_stop(facade);

    for (size_t i = 0; i < MAX_CONNECTIONS; i++)
        session_flow_destroy(receiver.slots[i].flow);

    moq_pq_threaded_destroy(facade);

    log_info("received video=%" PRId64 " audio=%" PRId64 "\n",
             receiver.sink.video_frames, receiver.sink.audio_frames);

out:
    media_sink_close(&receiver.sink);
    return status;
}
