#include "flatpkg.h"
#include "cli.h"
#define FPKG_MODULE "client"
#include "fpkglog.h"
#include "protocol.h"

#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>

#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void flatpkg_host_modules_emit(const char* msg) {
	char line[512];

	while (msg != NULL && *msg != '\0') {
		const char* nl = strchr(msg, '\n');
		size_t n = nl ? (size_t)(nl - msg) : strlen(msg);
		if (n >= sizeof(line)) n = sizeof(line) - 1;
		memcpy(line, msg, n);
		line[n] = '\0';
		if (n > 0) fpkg_errorf("%s", line);
		msg = nl ? nl + 1 : NULL;
	}
}

// A ref the daemon can take as written: a complete id (the same test
// install_req_prepare() uses to decide a lookup is needed) and a branch.
// Anything else is a choice, and the choice is this side's.
static bool ref_is_pinned(const char* s) {
	fpkg_ref_t r;

	if (s == NULL || ref_parse(s, &r) != 0) return false;
	bool complete = strchr(r.id, '.') != NULL || strchr(r.id, '/') != NULL;
	bool pinned = complete && r.branch != NULL;
	ref_free(&r);
	return pinned;
}

// FLATPKG_FORWARD_FDS names descriptors to carry into the sandbox on those same
// numbers. Mismatched numbers are refused, not dropped: silently losing one
// fails later.
static int forward_targets(int* fds, size_t* nfds, char* list, size_t listsz) {
	const char* s = cli_getenv("FLATPKG_FORWARD_FDS");
	const char* bad_at = NULL;
	size_t n = 0, off = 0;

	list[0] = '\0';
	*nfds = 0;
	if (s == NULL || *s == '\0') return 0;
	while (*s) {
		char* end;
		long v = strtol(s, &end, 10);
		if (end == s) {
			bad_at = s;
			goto bad;
		}
		if (v < 3 || v >= FP_MAX_FDS || fcntl((int)v, F_GETFD) < 0) {
			bad_at = s;
			goto bad;
		}
		for (size_t i = 0; i < n; i++)
			if (fds[i] == (int)v) {
				bad_at = s;
				goto bad;
			}
		if (n == FP_MAX_FDS) {
			bad_at = s;
			goto bad;
		}
		fds[n++] = (int)v;
		if (*end == '\0') break;
		if (*end != ',') {
			bad_at = end;
			goto bad;
		}
		s = end + 1;
		if (*s == '\0') {
			bad_at = end;
			goto bad;
		}
	}
	for (size_t i = 0; i < n; i++) {
		int k = snprintf(list + off, listsz - off, "%s%d", i ? "," : "",
				 fds[i]);
		if (k < 0 || (size_t)k >= listsz - off) {
			fpkg_errorf("FLATPKG_FORWARD_FDS is too long");
			return -1;
		}
		off += (size_t)k;
	}
	*nfds = n;
	return 0;
bad:
	fpkg_errorf("FLATPKG_FORWARD_FDS: %s is not an open descriptor between "
		    "3 and %d",
		    bad_at, FP_MAX_FDS - 1);
	return -1;
}

// remote-modify's settings as `key=value` lines, one per line: the daemon
// parses what the CLI parsed, so neither side keeps a second vocabulary.
static char* remote_modify_text(const cli_req_t* req) {
	struct {
		const char* key;
		const char* val;
	} rows[] = {
		{"url", req->url},
		{"branch", req->branch_name},
		{"title", req->title},
		{"comment", req->comment},
		{"description", req->description},
		{"homepage", req->homepage},
		{"icon", req->icon},
	};
	char buf[8192] = "";
	size_t off = 0;

	for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
		if (rows[i].val == NULL) continue;
		if (strchr(rows[i].val, '\n') != NULL) {
			fpkg_errorf("--%s cannot hold a newline", rows[i].key);
			return NULL;
		}
		if (!fpkg_buf_append(buf, sizeof(buf), &off, "%s=%s\n",
				     rows[i].key, rows[i].val)) {
			fpkg_errorf("too many remote changes");
			return NULL;
		}
	}
	if (req->gpg_verify >= 0 &&
	    !fpkg_buf_append(buf, sizeof(buf), &off, "gpg-verify=%d\n",
			     req->gpg_verify)) {
		fpkg_errorf("too many remote changes");
		return NULL;
	}
	return xstrdup(buf);
}

// A word naming a file on the caller's side.
static bool caller_repo_path(const char* s) {
	return s != NULL && (strncmp(s, "file://", 7) == 0 || s[0] == '/');
}

// Read a repo file here, where the caller's privileges are.  The bytes are all
// the daemon sees; it never opens a path the caller named.  A repo file is a
// few KB of text, so the cap is the point as much as the grammar.
static char* read_repo_file(const char* word) {
	const char* path = strncmp(word, "file://", 7) == 0 ? word + 7 : word;
	char* buf = NULL;

	if (fpkg_read_text_file(path, REPO_FILE_MAX, "repo file", &buf) != 0)
		return NULL;
	return buf;
}

// Read the caller's key file here, where the caller's privileges are: the
// daemon must never open a path the caller named as root (that turned group
// membership into a read of any root-owned file).  Only an armored key is
// accepted, and only up to the size the protocol carries.
#define KEY_FILE_MAX (64 * 1024)
static char* read_key_file(const char* path) {
	char* buf = NULL;

	if (fpkg_read_text_file(path, KEY_FILE_MAX, "key file", &buf) != 0)
		return NULL;
	if (strncmp(buf, "-----BEGIN PGP", 14) != 0) {
		fpkg_errorf("%s is not an armored PGP key", path);
		free(buf);
		return NULL;
	}
	return buf;
}

static void free_refs(char** v, size_t n) {
	for (size_t i = 0; i < n; i++) free(v[i]);
}

// Returns false when the request cannot be framed.  `reported` says the builder
// already named the reason, so the caller must not add a vaguer one.
static bool typed_request(const cli_req_t* req, fp_req_t* out, char** owned,
			  bool* reported) {
	const char* const* op = req->ops;
	size_t n = req->nops;

	memset(out, 0, sizeof(*out));
	*reported = false;
	switch (cli_req_cmd(req)) {
	case CMD_REMOTE_ADD: {
		const char* from = req->from;
		const char* url = n > 1 ? op[1] : "";

		out->type = FP_REQ_REMOTE_ADD;
		out->u.remote_add.name = (char*)(n > 0 ? op[0] : "");
		// A repo file is the caller's to read: it is the key's source,
		// and root opening a caller-named path is exactly the primitive
		// the key import no longer has.
		if (from != NULL && caller_repo_path(from)) {
			*owned = read_repo_file(from);
			if (*owned == NULL) {
				*reported = true;
				return false;
			}
			out->u.remote_add.data = *owned;
			from = "";
		} else if (from == NULL && caller_repo_path(url) &&
			   strstr(url, ".flatpakrepo") != NULL) {
			*owned = read_repo_file(url);
			if (*owned == NULL) {
				*reported = true;
				return false;
			}
			out->u.remote_add.data = *owned;
			url = "";
		}
		out->u.remote_add.url = (char*)url;
		out->u.remote_add.from = (char*)(from != NULL ? from : "");
		return n > 0;
	}
	case CMD_REMOTE_INFO: {
		const char* remote = n > 0 ? op[0] : "";
		const char* request = n > 1 ? op[1] : "";
		char want[600];

		snprintf(want, sizeof(want), "%s%s%s", request,
			 req->arch != NULL && *req->arch != '\0' ? "/" : "",
			 req->arch != NULL ? req->arch : "");
		out->type = FP_REQ_LOCAL_REF_INFO;
		out->u.local_ref_info.remote = (char*)remote;
		*owned = xstrdup(want);
		out->u.local_ref_info.ref = *owned;
		out->u.local_ref_info.commit =
			(char*)(req->commit != NULL ? req->commit : "");
		out->u.local_ref_info.flags =
			(req->app ? FP_REF_APP : 0) |
			(req->runtime ? FP_REF_RUNTIME : 0);
		return n >= 2;
	}
	case CMD_LIST_COMMITS:
		out->type = FP_REQ_LIST_COMMITS;
		out->u.list_commits.ref = (char*)(n > 0 ? op[0] : "");
		return n > 0;
	case CMD_SEARCH:
		out->type = FP_REQ_SEARCH;
		out->u.search.text = (char*)(n > 0 ? op[0] : "");
		return n > 0;
	case CMD_REMOTE_LIST:
		out->type = FP_REQ_REMOTE_LIST;
		return true;
	case CMD_REMOTE_DELETE:
		out->type = FP_REQ_REMOTE_DELETE;
		out->u.remote_delete.name = (char*)(n > 0 ? op[0] : "");
		return n > 0;
	case CMD_REMOTE_MODIFY:
		out->type = FP_REQ_REMOTE_MODIFY;
		out->u.remote_modify.name = (char*)(n > 0 ? op[0] : "");
		*owned = remote_modify_text(req);
		if (*owned == NULL) {
			*reported = true;
			return false;
		}
		out->u.remote_modify.changes = *owned;
		if (req->gpg_import != NULL) {
			out->u.remote_modify.gpg_data =
				read_key_file(req->gpg_import);
			if (out->u.remote_modify.gpg_data == NULL) {
				*reported = true;
				return false;
			}
		}
		return n > 0;
	case CMD_OVERRIDE:
		// Only the system scope is a request (cli_req_is_local() keeps
		// the rest in the caller's process). The text is allocated here
		// and owned by the caller.
		out->type = FP_REQ_OVERRIDE;
		out->u.override.app_id = (char*)(n > 0 ? op[0] : "");
		out->u.override.flags = req->over_reset ? FP_OVERRIDE_RESET : 0;
		*owned = overrides_to_text(&req->over);
		if (*owned == NULL) return false;
		out->u.override.changes = *owned;
		return true;
	case CMD_KILL:
		out->type = FP_REQ_KILL;
		out->u.kill.instance = (char*)(n > 0 ? op[0] : "");
		return n > 0;
	case CMD_IMPORT:
		out->type = FP_REQ_IMPORT;
		out->u.import.path = (char*)(n > 0 ? op[0] : "");
		return n > 0;
	case CMD_ROLLBACK:
		out->type = FP_REQ_ROLLBACK;
		out->u.rollback.ref = (char*)(n > 0 ? op[0] : "");
		out->u.rollback.commit = (char*)(n > 1 ? op[1] : "");
		return n > 0;
	case CMD_INSTALL:
		if (req->from == NULL) return false;
		out->type = FP_REQ_INSTALL_BUNDLE;
		return true;
	case CMD_RUN: {
		// A pipe or file is handed over as it is; a terminal becomes a
		// pty of the daemon's own, so the app never holds the user's.
		static char* noargs[1] = {NULL};
		size_t nrest = 0;
		if (n == 0) return false;
		while (req->rest != NULL && req->rest[nrest] != NULL) nrest++;
		out->type = FP_REQ_RUN;
		out->u.run.app_id = (char*)op[0];
		out->u.run.args =
			req->rest != NULL ? (char**)req->rest : noargs;
		out->u.run.nargs = nrest;
		out->u.run.command =
			req->run.command ? req->run.command : (char*)"";
		out->u.run.branch =
			req->run.branch ? req->run.branch : (char*)"";
		out->u.run.arch = req->run.arch ? req->run.arch : (char*)"";
		out->u.run.flags =
			(req->run.devel ? FP_RUN_DEVEL : 0) |
			(req->run.clearenv ? FP_RUN_CLEARENV : 0) |
			(req->run.die_with_parent ? FP_RUN_DIE_WITH_PARENT
						  : 0) |
			(req->run.file_forwarding ? FP_RUN_FILE_FORWARDING : 0);
		out->u.run.sockets = req->run.sockets.items;
		out->u.run.nsockets = req->run.sockets.count;
		out->u.run.devices = req->run.devices.items;
		out->u.run.ndevices = req->run.devices.count;
		out->u.run.shares = req->run.shares.items;
		out->u.run.nshares = req->run.shares.count;
		out->u.run.fs_add = req->run.fs_add.items;
		out->u.run.nfs_add = req->run.fs_add.count;
		out->u.run.fs_remove = req->run.fs_remove.items;
		out->u.run.nfs_remove = req->run.fs_remove.count;
		out->u.run.envs = req->run.envs.items;
		out->u.run.nenvs = req->run.envs.count;
		return true;
	}
	case CMD_ENTER: {
		static char* nocommand[1] = {NULL};
		size_t ncmd = 0;
		if (n == 0) return false;
		while (req->rest != NULL && req->rest[ncmd] != NULL) ncmd++;
		out->type = FP_REQ_ENTER;
		out->u.enter.instance = (char*)op[0];
		out->u.enter.command =
			req->rest != NULL ? (char**)req->rest : nocommand;
		out->u.enter.ncommand = ncmd;
		return true;
	}
	case CMD_EXPORTS:
		out->type = FP_REQ_EXPORTS;
		return true;
	default:
		return false;
	}
}

// Send a frame the caller built and owns; 0 or the errno to report.
static int send_frame(int fd, nvlist_t* nvl) {
	int e = fp_frame_send(fd, nvl);

	nvlist_destroy(nvl);
	if (e != FP_P_OK) return errno ? errno : EIO;
	return 0;
}

static int send_req(int fd, uint32_t id, const fp_req_t* r) {
	nvlist_t* nvl = NULL;

	if (fp_req_encode(&nvl, id, r) != FP_P_OK) return EIO;
	return send_frame(fd, nvl);
}

static int read_ack(int fd, uint64_t* op_id) {
	nvlist_t* nvl = NULL;
	fp_ack_t ack;
	int e, rc;

	if (fp_frame_recv(fd, &nvl) != FP_P_OK) return -1;
	e = fp_ack_decode(nvl, NULL, &ack);
	nvlist_destroy(nvl);
	if (e != FP_P_OK) return -1;
	rc = 0;
	if (ack.type == FP_ACK_ERR) {
		fpkg_errorf("%s", ack.message ? ack.message : "refused");
		rc = 1;
	} else if (op_id != NULL) {
		*op_id = ack.op_id;
	}
	fp_ack_free(&ack);
	return rc;
}

static void send_env(int fd, uint32_t id) {
	char** env = cli_environ();
	size_t n = 0;
	while (env != NULL && env[n] != NULL) n++;
	if (n > 512) n = 512;
	fp_req_t r;
	memset(&r, 0, sizeof(r));
	r.type = FP_REQ_ENV;
	r.u.env.vars = env;
	r.u.env.nvars = n;
	if (send_req(fd, id, &r) == 0) (void)read_ack(fd, NULL);
}

static void render_log(const fp_event_t* ev) {
	fp_logf(ev->u.log.scope && *ev->u.log.scope ? ev->u.log.scope
						    : "daemon",
		"", (int)ev->u.log.level, "%s",
		ev->u.log.text ? ev->u.log.text : "");
}

static int prefetch_meta(int fd, const char* const* refs, size_t n) {
	fp_req_t r;
	nvlist_t* nvl = NULL;
	int e;

	if (n == 0) return 0;
	memset(&r, 0, sizeof(r));
	r.type = FP_REQ_PREFETCH;
	r.u.prefetch.remote = "";
	r.u.prefetch.refs = (char**)refs;
	r.u.prefetch.nrefs = n;
	e = fp_req_encode(&nvl, 3, &r);
	if (e == FP_P_OK) e = fp_frame_send(fd, nvl);
	nvlist_destroy(nvl);
	if (e != FP_P_OK || read_ack(fd, NULL) != 0) return 1;

	for (;;) {
		fp_event_t ev;
		nvl = NULL;
		if (fp_frame_recv(fd, &nvl) != FP_P_OK) return 1;
		e = fp_event_decode(nvl, NULL, &ev);
		nvlist_destroy(nvl);
		if (e != FP_P_OK) return 1;
		if (ev.type == FP_EV_META) {
			if (ev.u.meta.ref == NULL ||
			    ev.u.meta.metadata == NULL ||
			    ostree_plan_meta_add(ev.u.meta.ref,
						 ev.u.meta.metadata) != 0) {
				fp_event_free(&ev);
				return 1;
			}
		} else if (ev.type == FP_EV_OP_LOG) {
			render_log(&ev);
		} else if (ev.type == FP_EV_OP_FINISHED) {
			int rc = (int)ev.u.finished.status;
			fp_event_free(&ev);
			return rc == 0 ? 0 : 1;
		}
		fp_event_free(&ev);
	}
}

// A file in this client's own state directory.  It is not package data:
// the daemon only maps it to clients/<hello client>/<name>.
static int state_declare(int fd, uint32_t id, const char* name) {
	fp_req_t r;
	char* names[1] = {(char*)name};

	memset(&r, 0, sizeof(r));
	r.type = FP_REQ_CLIENT_DECLARE;
	r.u.client_declare.names = names;
	r.u.client_declare.nnames = 1;
	if (send_req(fd, id, &r) != 0) return -1;
	return read_ack(fd, NULL) == 0 ? 0 : -1;
}

static int state_write(int fd, uint32_t id, const char* name,
		       const char* data) {
	fp_req_t r;

	memset(&r, 0, sizeof(r));
	r.type = FP_REQ_CLIENT_STATE;
	r.u.client_state.flags = FP_CLIENT_STATE_WRITE;
	r.u.client_state.name = (char*)name;
	r.u.client_state.data = (char*)data;
	if (send_req(fd, id, &r) != 0) return -1;
	return read_ack(fd, NULL) == 0 ? 0 : -1;
}

typedef struct {
	cli_req_t req;
	fp_req_t typed;
	char* owned;
	int fd;
	bool plan_install;
	bool plan_remove;
	bool plan_upgrade;
	bool have_plan;
	uint32_t req_id;
	int fwd[FP_MAX_FDS];
	size_t nfwd;
	char fwlist[512];
	char* ref_store[64];
	const char* refs[64];
	size_t nresolved;
	fpkg_plan_t plan;
	fp_change_row_t plan_rows[FP_APPLY_MAX];
	char* plan_world;
	bool user;
	// A launch from the user installation goes to the root daemon, which
	// can create a jail; it names the user store in the request.
	bool launch_via_root;
	char user_socket[PATH_MAX];
	char store[PATH_MAX];
} typed_ctx_t;

static void typed_ctx_free(typed_ctx_t* c) {
	if (c->fd >= 0) close(c->fd);
	if (c->have_plan) fpkg_plan_free(&c->plan);
	free(c->plan_world);
	free_refs(c->ref_store, c->nresolved);
	cli_req_free(&c->req);
	free(c->owned);
}

static int connect_socket(typed_ctx_t* c, const char* path) {
	struct sockaddr_un sa;
	int fd;

	fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0) return -1;
	memset(&sa, 0, sizeof(sa));
	sa.sun_family = AF_UNIX;
	if (strlcpy(sa.sun_path, path, sizeof(sa.sun_path)) >=
	    sizeof(sa.sun_path)) {
		close(fd);
		errno = ENAMETOOLONG;
		return -1;
	}
	if (connect(fd, (struct sockaddr*)&sa, sizeof(sa)) != 0) {
		int err = errno;

		close(fd);
		errno = err;
		return -1;
	}
	c->fd = fd;
	return 0;
}

// The user daemon is a service: the client detaches it, waits for the
// intermediate child, then for the socket.  flatpkgd --user inherits
// FLATPKG_STORE and XDG_RUNTIME_DIR from this process.
static int start_user_daemon(const char* path) {
	pid_t pid = fork();
	int status;

	if (pid < 0) return -1;
	if (pid == 0) {
		pid_t mid = fork();

		if (mid < 0) _exit(1);
		if (mid > 0) _exit(0);
		(void)setsid();
		int devnull = open("/dev/null", O_RDWR);
		if (devnull >= 0) {
			(void)dup2(devnull, STDIN_FILENO);
			(void)dup2(devnull, STDOUT_FILENO);
			(void)dup2(devnull, STDERR_FILENO);
			if (devnull > 2) close(devnull);
		}
		execl(FPKG_DAEMON_PATH, "flatpkgd", "--user", (char*)NULL);
		_exit(127);
	}
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR);
	if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return -1;
	for (int i = 0; i < 100; i++) {
		if (access(path, F_OK) == 0) return 0;
		usleep(50000);
	}
	return -1;
}

static int typed_unreachable(const typed_ctx_t* c, int err) {
	return daemon_unreachable_path(
		c->user && !c->launch_via_root ? c->user_socket : FPKG_SOCKET,
		err);
}

static int typed_connect(typed_ctx_t* c) {
	const char* path =
		c->user && !c->launch_via_root ? c->user_socket : FPKG_SOCKET;
	bool started = false;

	ignore_sigpipe();
	for (int attempt = 0; attempt < 100; attempt++) {
		if (connect_socket(c, path) == 0) {
			// The user daemon's socket can be answered by anyone
			// who can create the directory; only this uid may serve
			// it.
			if (c->user && !c->launch_via_root) {
				uid_t peer = (uid_t)-1;
				gid_t pgid = (gid_t)-1;

				if (getpeereid(c->fd, &peer, &pgid) != 0 ||
				    peer != getuid()) {
					close(c->fd);
					c->fd = -1;
					return daemon_unreachable_path(path,
								       EACCES);
				}
			}
			return 0;
		}
		int err = errno;

		if (!c->user) return daemon_unreachable_path(path, err);
		if ((err == ENOENT || err == ECONNREFUSED) && !started) {
			started = true;
			if (start_user_daemon(path) == 0) continue;
		}
		if (err != ENOENT && err != ECONNREFUSED)
			return daemon_unreachable_path(path, err);
		usleep(50000);
	}
	return daemon_unreachable_path(path, ENOENT);
}

static int typed_handshake(typed_ctx_t* c) {
	fp_req_t hello;
	char why[768];
	int e;

	// Refuse here, before anything runs: the missing modules are a fact
	// about this host and the user is the one who can load them.
	if (flatpkg_host_modules_message(why, sizeof(why))) {
		flatpkg_host_modules_emit(why);
		return 1;
	}
	memset(&hello, 0, sizeof(hello));
	hello.type = FP_REQ_HELLO;
	hello.u.hello.version = FP_PROTO_VERSION;
	hello.u.hello.client = "flatpkg";
	e = send_req(c->fd, 1, &hello);
	if (e != 0 || read_ack(c->fd, NULL) != 0)
		return typed_unreachable(c, e ? e : EIO);
	send_env(c->fd, 2);
	if ((c->plan_install || c->plan_remove || c->plan_upgrade) &&
	    state_declare(c->fd, 8, "world") != 0) {
		fpkg_errorf("flatpkgd refused the client state");
		return 1;
	}
	return 0;
}

static int typed_send_stdio(typed_ctx_t* c) {
	fp_req_t sio;
	nvlist_t* nvl = NULL;
	int e;

	// The daemon relays this stdin to the app's pty, so it must arrive
	// unedited and unechoed; the pty does both. Only stdin: stdout and
	// stderr may be files.
	if (isatty(STDIN_FILENO)) client_enter_raw_stdin();
	// The caller's own stdio goes with the run, not through us.
	memset(&sio, 0, sizeof(sio));
	sio.type = FP_REQ_STDIO;
	sio.u.stdio.count = FP_STDIO_FDS;
	e = fp_req_encode(&nvl, 4, &sio);
	if (e == FP_P_OK) {
		nvlist_add_descriptor(nvl, FP_FD_STDIN, STDIN_FILENO);
		nvlist_add_descriptor(nvl, FP_FD_STDOUT, STDOUT_FILENO);
		nvlist_add_descriptor(nvl, FP_FD_STDERR, STDERR_FILENO);
		if (nvlist_error(nvl) != 0) e = FP_P_ERR_NOMEM;
	}
	if (e == FP_P_OK) e = fp_frame_send(c->fd, nvl);
	nvlist_destroy(nvl);
	if (e != FP_P_OK || read_ack(c->fd, NULL) != 0)
		return typed_unreachable(c, EIO);
	return 0;
}

// A partial name, a missing branch, or a kind the request does not spell is
// the caller's choice: the daemon takes exact refs only, and the menu needs
// the terminal this process has.  A branch alone does not make the kind
// known, so even a complete ref is looked up when it names none.
static int typed_resolve_refs(typed_ctx_t* c) {
	size_t n = c->req.nops;

	for (size_t k = 0; k < n; k++) {
		const char* op = c->req.ops[k];
		unsigned spelled = ref_kind_prefix(op);

		if (ref_is_pinned(op) &&
		    (spelled != 0 || c->req.app || c->req.runtime)) {
			c->refs[k] = op;
			continue;
		}
		unsigned kinds = (c->req.app ? FPKG_REF_APP : 0u) |
				 (c->req.runtime ? FPKG_REF_RUNTIME : 0u);
		c->ref_store[k] = ostree_resolve_install_request(op, kinds);
		if (c->ref_store[k] == NULL) return 1;
		c->refs[k] = c->ref_store[k];
		c->nresolved = k + 1;
	}
	return 0;
}

static bool typed_apply_from_plan(typed_ctx_t* c, const char* what) {
	c->plan_world = world_to_text(&c->plan.world);
	if (c->plan_world == NULL || c->plan.cs.count > FP_APPLY_MAX) {
		fpkg_errorf("cannot encode the %s plan", what);
		free(c->plan_world);
		c->plan_world = NULL;
		return false;
	}
	for (size_t k = 0; k < c->plan.cs.count; k++) {
		c->plan_rows[k].type = (uint32_t)c->plan.cs.items[k].type;
		c->plan_rows[k].ref = c->plan.cs.items[k].ref;
		c->plan_rows[k].old_version = c->plan.cs.items[k].old_version;
		c->plan_rows[k].new_version = c->plan.cs.items[k].new_version;
	}
	memset(&c->typed, 0, sizeof(c->typed));
	c->typed.type = FP_REQ_APPLY;
	c->typed.u.apply.flags = 0;
	c->typed.u.apply.remote = c->plan.remote != NULL ? c->plan.remote : "";
	c->typed.u.apply.rows = c->plan_rows;
	c->typed.u.apply.nrows = c->plan.cs.count;
	return true;
}

static void info_line(char*** lines, size_t* n, const char* fmt, ...) {
	char buf[FP_MAX_MSG];
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	*lines = realloc(*lines, (*n + 1) * sizeof(**lines));
	if (*lines == NULL) {
		fpkg_errorf("out of memory");
		exit(1);
	}
	(*lines)[(*n)++] = xstrdup(buf);
}

static uint64_t info_dir_size(const char* path) {
	char* paths[2] = {(char*)path, NULL};
	FTS* ft = fts_open(paths, FTS_PHYSICAL | FTS_XDEV, NULL);
	FTSENT* e;
	uint64_t total = 0;

	if (ft == NULL) return 0;
	while ((e = fts_read(ft)) != NULL)
		if (e->fts_info != FTS_D && e->fts_statp != NULL)
			total += (uint64_t)e->fts_statp->st_size;
	fts_close(ft);
	return total;
}

// Lines for one app in the pending plan.  An app not deployed yet has only
// the ref and its remote; the rest comes from its installed metadata.
static void info_kv(char*** lines, size_t* n, const char* key,
		    const char* value) {
	info_line(lines, n, FP_SGR_DIM "%-16s" FP_SGR_RESET " %s", key,
		  value != NULL && *value != '\0' ? value : "-");
}

static void info_raw_metadata(char*** lines, size_t* n, const char* text) {
	info_line(lines, n, "");
	info_line(lines, n, FP_SGR_BOLD "Metadata" FP_SGR_RESET);
	for (const char* p = text; *p != '\0';) {
		const char* end = strchr(p, '\n');
		char buf[FP_MAX_MSG];
		size_t len;

		if (end == NULL) end = p + strlen(p);
		len = (size_t)(end - p);
		if (len >= sizeof(buf) - 1) len = sizeof(buf) - 2;
		memcpy(buf, p, len);
		buf[len] = '\0';
		{
			char* eq = strchr(buf, '=');

			if (eq != NULL) {
				*eq = '\0';
				info_kv(lines, n, buf, eq + 1);
			} else {
				info_line(lines, n, "%s", buf);
			}
		}
		p = *end == '\n' ? end + 1 : end;
	}
}

// Lines for one app in the pending plan.  An app not deployed yet has only
// the prefetched metadata; the rest comes from its installed metadata.
static void typed_app_info(typed_ctx_t* c, const char* id, char*** lines,
			   size_t* n) {
	sandbox_t sb;
	fp_metadata_t meta;
	const char* remote = "-";

	for (size_t i = 0; i < c->plan.cs.count; i++) {
		flatpkg_change_t* row = &c->plan.cs.items[i];

		if (row->remote != NULL && strstr(row->ref, id) != NULL)
			remote = row->remote;
	}
	info_line(lines, n, FP_SGR_BOLD "%-16s %s" FP_SGR_RESET, "Field",
		  "Value");
	info_line(lines, n,
		  "---------------- --------------------------------");
	info_kv(lines, n, "App", id);
	info_kv(lines, n, "Remote", remote);

	char probe[PATH_MAX];
	struct stat pst;

	snprintf(probe, sizeof(probe), "%s/app/%s", store_root(), id);
	if (stat(probe, &pst) != 0 || !S_ISDIR(pst.st_mode) ||
	    store_resolve(id, &sb, &meta) != 0) {
		// The install planner already prefetched the planned refs; use
		// that instead of asking ostree again just to show info.
		const char* text = ostree_plan_meta_find(id);
		const char* ref = NULL;

		for (size_t i = 0; i < c->plan.cs.count; i++) {
			if (strstr(c->plan.cs.items[i].ref, id) != NULL) {
				ref = c->plan.cs.items[i].ref;
				break;
			}
		}
		if (text == NULL) {
			fp_spin_t sp = fp_spin_init("ostree", "",
						    "fetching metadata...");

			fp_spin_tick(&sp);
			if (ref != NULL && prefetch_meta(c->fd, &ref, 1) == 0) {
				fp_spin_finishf(&sp, 1, "fetched metadata");
				text = ostree_plan_meta_find(id);
			} else {
				fp_spin_finishf(&sp, 0,
						"could not fetch metadata");
			}
		}
		info_kv(lines, n, "Installed size", "not installed yet");
		if (text != NULL) {
			const char* p = text;

			while (*p != '\0') {
				const char* end = strchr(p, '\n');
				char buf[FP_MAX_MSG], *eq;
				size_t len;

				if (end == NULL) end = p + strlen(p);
				len = (size_t)(end - p);
				if (len >= sizeof(buf) - 1)
					len = sizeof(buf) - 2;
				memcpy(buf, p, len);
				buf[len] = '\0';
				eq = strchr(buf, '=');
				if (eq != NULL) {
					*eq = '\0';
					if (strcmp(buf, "version") == 0)
						info_kv(lines, n, "Version",
							eq + 1);
					else if (strcmp(buf, "runtime") == 0)
						info_kv(lines, n, "Runtime",
							eq + 1);
					else if (strcmp(buf, "sdk") == 0)
						info_kv(lines, n, "SDK",
							eq + 1);
					else if (strcmp(buf, "command") == 0)
						info_kv(lines, n, "Command",
							eq + 1);
				}
				p = *end == '\n' ? end + 1 : end;
			}
			info_raw_metadata(lines, n, text);
		} else {
			info_kv(lines, n, "Metadata status", "unavailable");
		}
		return;
	}
	overrides_apply(&meta, sb.app_id);

	char arch[64], branch[64];
	char tmp[PATH_MAX];
	snprintf(tmp, sizeof(tmp), "%s", sb.app_files_dir);
	char* slash = strrchr(tmp, '/');
	if (slash != NULL) *slash = '\0';
	slash = strrchr(tmp, '/');
	snprintf(branch, sizeof(branch), "%s", slash ? slash + 1 : "-");
	if (slash) *slash = '\0';
	slash = strrchr(tmp, '/');
	snprintf(arch, sizeof(arch), "%s", slash ? slash + 1 : "-");
	{
		char ref[512];

		snprintf(ref, sizeof(ref), "app/%s/%s/%s", sb.app_id, arch,
			 branch);
		info_kv(lines, n, "Ref", ref);
	}
	info_kv(lines, n, "Version", meta.version);
	info_kv(lines, n, "Runtime", meta.runtime_ref);
	info_kv(lines, n, "SDK", meta.sdk_ref);
	{
		char origin[256] = "", opath[PATH_MAX];
		FILE* f;

		snprintf(opath, sizeof(opath), "%s/../.origin", tmp);
		f = fopen(opath, "r");
		if (f != NULL) {
			if (fgets(origin, sizeof(origin), f) == NULL)
				origin[0] = '\0';
			fclose(f);
		}
		trim(origin);
		info_kv(lines, n, "Origin", origin[0] ? origin : remote);
	}
	{
		char size[64];

		snprintf(size, sizeof(size), "%.1f MiB",
			 (double)info_dir_size(sb.app_files_dir) / 1048576.0);
		info_kv(lines, n, "Installed size", size);
	}
	info_line(lines, n, "");
	info_line(lines, n, FP_SGR_BOLD "Permissions" FP_SGR_RESET);
	info_line(lines, n,
		  "---------------- --------------------------------");
	{
		char* text = overrides_to_text(&meta);
		char *save = NULL, *ln;

		if (text != NULL) {
			for (ln = strtok_r(text, "\n", &save); ln;
			     ln = strtok_r(NULL, "\n", &save)) {
				char* eq = strchr(ln, '=');

				if (eq != NULL) {
					*eq = '\0';
					info_kv(lines, n, ln, eq + 1);
				} else {
					info_line(lines, n, "%s", ln);
				}
			}
			free(text);
		}
	}
	info_line(lines, n, "");
	info_line(lines, n, FP_SGR_BOLD "Metadata" FP_SGR_RESET);
	info_line(lines, n,
		  "---------------- --------------------------------");
	{
		char mpath[PATH_MAX];
		FILE* f;

		snprintf(mpath, sizeof(mpath), "%s/metadata", tmp);
		f = fopen(mpath, "r");
		if (f != NULL) {
			char buf[FP_MAX_MSG];
			while (fgets(buf, sizeof(buf), f) != NULL) {
				size_t len = strlen(buf);
				char* eq;

				while (len > 0 && (buf[len - 1] == '\n' ||
						   buf[len - 1] == '\r'))
					buf[--len] = '\0';
				eq = strchr(buf, '=');
				if (eq != NULL) {
					*eq = '\0';
					info_kv(lines, n, buf, eq + 1);
				} else {
					info_line(lines, n, "%s", buf);
				}
			}
			fclose(f);
		}
	}
	fp_metadata_free(&meta);
	free(sb.app_id);
	free(sb.app_files_dir);
	free(sb.runtime_dir);
}

static void typed_show_info(void* ctx) {
	typed_ctx_t* c = ctx;
	char** apps = NULL;
	size_t napps = 0;

	for (size_t i = 0; i < c->plan.cs.count; i++) {
		flatpkg_change_t* row = &c->plan.cs.items[i];
		fpkg_ref_t r;
		bool seen = false;

		// KEEP rows are not in the changes table either.
		if (row->type == FP_CHANGE_KEEP) continue;
		if (ref_parse(row->ref, &r) != 0) continue;
		if (r.id != NULL && strchr(r.id, '.') != NULL) {
			for (size_t k = 0; k < napps; k++)
				if (strcmp(apps[k], r.id) == 0) seen = true;
			if (!seen) {
				apps = realloc(apps,
					       (napps + 1) * sizeof(*apps));
				if (apps == NULL) {
					fpkg_errorf("out of memory");
					exit(1);
				}
				apps[napps++] = xstrdup(r.id);
			}
		}
		ref_free(&r);
	}
	if (napps > 0) {
		int pick = fp_prompt_menu("which app to see?",
					  (const char* const*)apps, napps);

		if (pick >= 0) {
			char** lines = NULL;
			size_t nlines = 0;

			typed_app_info(c, apps[pick], &lines, &nlines);
			fp_pager((const char* const*)lines, nlines);
			for (size_t i = 0; i < nlines; i++) free(lines[i]);
			free(lines);
		}
	}
	for (size_t i = 0; i < napps; i++) free(apps[i]);
	free(apps);
}

static int typed_confirm(typed_ctx_t* c) {
	// The prompt reads a key from our own stdin and otherwise answers its
	// default, which is yes: never answer for the user.
	if (!fpkg_interactive() || !isatty(STDIN_FILENO)) {
		fpkg_errorf("no terminal attached; pass -y to proceed");
		return 1;
	}
	fp_confirm_choice_t choice = fp_prompt_confirm_choice(
		"Apply changes?", true, typed_show_info, c);

	return choice == FP_CONFIRM_YES ? 0 : 1;
}

static bool typed_plan_install(typed_ctx_t* c, int* status) {
	flatpkg_dep_kind_t kinds[FP_APPLY_MAX];
	const char* commits[FP_APPLY_MAX];
	const char* prefetch_refs[FP_APPLY_MAX];
	size_t nprefetch = 0;
	size_t n = c->req.nops;

	for (size_t k = 0; k < n; k++) {
		unsigned spelled = ref_kind_prefix(c->refs[k]);

		kinds[k] = (spelled != 0 ? spelled & FPKG_REF_RUNTIME
					 : c->req.runtime)
				   ? FLATPKG_DEP_KIND_RUNTIME
				   : FLATPKG_DEP_KIND_APP;
		commits[k] = c->req.commit;
		if (kinds[k] == FLATPKG_DEP_KIND_APP)
			prefetch_refs[nprefetch++] = c->refs[k];
	}
	if (prefetch_meta(c->fd, prefetch_refs, nprefetch) != 0 ||
	    ostree_plan_install(c->refs, commits, kinds, n, c->req.reinstall,
				&c->plan) != 0) {
		ostree_plan_meta_reset();
		*status = 1;
		return false;
	}
	// The runtime and extension metadata is not in the app-ref prefetch;
	// fetch every planned ref so the planner's metadata reads hit the cache
	// instead of spawning ostree again.
	if (c->plan.cs.count > 0) {
		const char* planned[FP_APPLY_MAX];
		size_t nplanned = 0;

		for (size_t k = 0; k < c->plan.cs.count && k < FP_APPLY_MAX;
		     k++) {
			flatpkg_change_t* row = &c->plan.cs.items[k];
			// Only rows that will be changed need metadata.  The
			// solver leaves a KEEP row for every installed app;
			// prefetching those used first_remote(), which is the
			// wrong remote for apps from another repo, and failed
			// the whole install.
			if (row->type != FP_CHANGE_INSTALL &&
			    row->type != FP_CHANGE_UPGRADE &&
			    row->type != FP_CHANGE_DOWNGRADE &&
			    row->type != FP_CHANGE_REINSTALL)
				continue;
			// The solver writes extension rows as
			// extension/<id>/...; the remote publishes them under
			// the runtime prefix, so they are not directly
			// fetchable and are left to the planner.
			if (strncmp(row->ref, "extension/", 10) == 0) continue;
			planned[nplanned++] = row->ref;
		}
		if (prefetch_meta(c->fd, planned, nplanned) != 0) {
			ostree_plan_meta_reset();
			*status = 1;
			return false;
		}
	}
	c->have_plan = true;
	if (c->req.g.simulate) {
		fpkg_infof("(simulate: no changes made)");
		ostree_plan_meta_reset();
		*status = 0;
		return false;
	}
	if (!c->req.assume_yes && typed_confirm(c) != 0) {
		fpkg_errorf("aborted");
		ostree_plan_meta_reset();
		*status = 1;
		return false;
	}
	if (!typed_apply_from_plan(c, "install")) {
		ostree_plan_meta_reset();
		*status = 1;
		return false;
	}
	ostree_plan_meta_reset();
	return true;
}

static bool typed_plan_remove(typed_ctx_t* c, int* status) {
	if (ostree_plan_remove((const char**)c->req.ops, c->req.nops,
			       c->req.rdepends, &c->plan) != 0) {
		*status = 1;
		return false;
	}
	c->have_plan = true;
	if (c->req.g.simulate) {
		fpkg_infof("(simulate: no changes made)");
		*status = c->plan.absent && !c->plan.had_work ? 1 : 0;
		return false;
	}
	if (!c->req.assume_yes && typed_confirm(c) != 0) {
		fpkg_errorf("aborted");
		*status = 1;
		return false;
	}
	if (!typed_apply_from_plan(c, "removal")) {
		*status = 1;
		return false;
	}
	return true;
}

static bool typed_plan_upgrade(typed_ctx_t* c, int* status) {
	unsigned uf = FLATPKG_SOLVERF_UPGRADE;

	if (c->req.prune) uf |= FLATPKG_SOLVERF_PRUNE;
	if (c->req.available) uf |= FLATPKG_SOLVERF_AVAILABLE;
	if (c->req.g.simulate) uf |= FLATPKG_SOLVERF_SIMULATE;
	if (ostree_plan_upgrade(uf, (const char* const*)c->req.ops, c->req.nops,
				&c->plan) != 0) {
		*status = 1;
		return false;
	}
	c->have_plan = true;
	if (!c->plan.had_work) {
		*status = 0;
		return false;
	}
	if (c->req.g.simulate) {
		fpkg_infof("(simulate: no changes made)");
		*status = 0;
		return false;
	}
	if (!c->req.assume_yes && typed_confirm(c) != 0) {
		fpkg_errorf("aborted");
		*status = 1;
		return false;
	}
	if (!typed_apply_from_plan(c, "upgrade")) {
		*status = 1;
		return false;
	}
	return true;
}

static bool typed_make_plan(typed_ctx_t* c, int* status) {
	if (c->plan_install) return typed_plan_install(c, status);
	if (c->plan_remove) return typed_plan_remove(c, status);
	if (c->plan_upgrade) return typed_plan_upgrade(c, status);
	return true;
}

static int typed_send_request(typed_ctx_t* c) {
	uint64_t op_id = 0;
	int e;

	if (c->typed.type == FP_REQ_INSTALL_BUNDLE) {
		// The path is the caller's, and this process may be root (the
		// system helper runs `install --from`): a symlink here would
		// make root read whatever it names.
		int bfd = open(c->req.from, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
		nvlist_t* nvl = NULL;
		struct stat bst;

		if (bfd < 0) {
			fpkg_errorf("cannot open %s: %s", c->req.from,
				    strerror(errno));
			return 1;
		}
		if (fstat(bfd, &bst) != 0 || !S_ISREG(bst.st_mode)) {
			fpkg_errorf("%s is not a regular file", c->req.from);
			close(bfd);
			return 1;
		}
		e = fp_req_encode(&nvl, c->req_id, &c->typed);
		if (e == FP_P_OK) {
			nvlist_add_descriptor(nvl, FP_FD_BUNDLE, bfd);
			if (nvlist_error(nvl) != 0) e = FP_P_ERR_NOMEM;
		}
		if (e == FP_P_OK) {
			e = send_frame(c->fd, nvl);
		} else {
			nvlist_destroy(nvl);
			e = EIO;
		}
		close(bfd);
	} else if (c->typed.type == FP_REQ_RUN && c->nfwd > 0) {
		// The descriptors go with the request itself: the daemon
		// applies them just before the launch and only for this run.
		nvlist_t* nvl = NULL;

		e = fp_req_encode(&nvl, c->req_id, &c->typed);
		for (size_t i = 0; e == FP_P_OK && i < c->nfwd; i++) {
			char name[32];

			snprintf(name, sizeof(name), FP_FD_PREFIX "%d",
				 c->fwd[i]);
			nvlist_add_descriptor(nvl, name, c->fwd[i]);
		}
		if (e == FP_P_OK && nvlist_error(nvl) != 0) e = FP_P_ERR_NOMEM;
		if (e == FP_P_OK) {
			e = send_frame(c->fd, nvl);
		} else {
			nvlist_destroy(nvl);
			e = EIO;
		}
	} else {
		e = send_req(c->fd, c->req_id, &c->typed);
	}
	if (e != 0) return typed_unreachable(c, e);
	int rc = read_ack(c->fd, &op_id);
	if (rc != 0) return rc < 0 ? typed_unreachable(c, EIO) : rc;
	return 0;
}

// One bar per progress stage: parallel pulls report at once, and reusing a
// single bar would draw them on top of each other.
#define TYPED_MAX_BARS 16

typedef struct {
	char* stage;
	fp_bar_t bar;
} typed_bar_slot_t;

typedef struct {
	typed_bar_slot_t slot[TYPED_MAX_BARS];
} typed_bars_t;

static fp_bar_t* typed_bar_for(typed_bars_t* bars, const char* stage,
			       uint64_t total) {
	for (size_t i = 0; i < TYPED_MAX_BARS; i++)
		if (bars->slot[i].stage != NULL &&
		    strcmp(bars->slot[i].stage, stage) == 0)
			return &bars->slot[i].bar;
	for (size_t i = 0; i < TYPED_MAX_BARS; i++) {
		if (bars->slot[i].stage != NULL) continue;
		bars->slot[i].stage = xstrdup(stage);
		bars->slot[i].bar =
			fp_bar_init("daemon", "", bars->slot[i].stage, total);
		return &bars->slot[i].bar;
	}
	return NULL;
}

static void typed_bar_drop(typed_bars_t* bars, fp_bar_t* b) {
	for (size_t i = 0; i < TYPED_MAX_BARS; i++) {
		if (bars->slot[i].stage == NULL || &bars->slot[i].bar != b)
			continue;
		fp_bar_dismiss(b);
		free(bars->slot[i].stage);
		bars->slot[i].stage = NULL;
		memset(&bars->slot[i].bar, 0, sizeof(bars->slot[i].bar));
		return;
	}
}

static void typed_bars_clear(typed_bars_t* bars) {
	for (size_t i = 0; i < TYPED_MAX_BARS; i++) {
		if (bars->slot[i].stage == NULL) continue;
		fp_bar_dismiss(&bars->slot[i].bar);
		free(bars->slot[i].stage);
		bars->slot[i].stage = NULL;
	}
}

static int typed_render(typed_ctx_t* c) {
	int exit_code = 1;
	bool finished = false;
	bool said_error = false;
	bool print_error = false;
	typed_bars_t bars;
	int e;

	memset(&bars, 0, sizeof(bars));

	while (!finished) {
		nvlist_t* nvl = NULL;
		fp_event_t ev;

		if (fp_frame_recv(c->fd, &nvl) != FP_P_OK) break;
		e = fp_event_decode(nvl, NULL, &ev);
		nvlist_destroy(nvl);
		if (e != 0) break;
		switch (ev.type) {
		case FP_EV_OP_LOG:
			if (ev.u.log.level >= FP_LEVEL_ERROR) said_error = true;
			render_log(&ev);
			break;
		case FP_EV_OP_TABLE: {
			// The daemon sends the cells; this side draws them as
			// it draws its own table, so a plan reads the same
			// whichever side worked it out.
			const size_t nc = ev.u.table.ncols,
				     nr = ev.u.table.nrows;
			const char* const** rows =
				calloc(nr + 1, sizeof(*rows));
			if (rows != NULL) {
				for (size_t r = 0; r < nr; r++)
					rows[r] = (const char* const*)&ev.u
							  .table.cells[r * nc];
				fp_print_table(
					(const char* const*)ev.u.table.headers,
					nc, (const char* const* const*)rows, nr,
					FP_TABLE_OUTPUT);
				free(rows);
			}
			break;
		}
		case FP_EV_OP_PROGRESS: {
			// A bar is for a person at a terminal; into a pipe or
			// file it is one line per update, and the log records
			// already say what finished.
			uint64_t total = ev.u.progress.total;
			uint64_t cur = ev.u.progress.current;
			fp_bar_t* b;

			if (total == 0 || !fp_is_tty()) break;
			b = typed_bar_for(
				&bars,
				ev.u.progress.stage ? ev.u.progress.stage : "",
				total);
			if (b == NULL) break;
			fp_bar_update(b, cur);
			// The worker's final 100% is followed by its result
			// line.
			if (cur >= total) typed_bar_drop(&bars, b);
			break;
		}
		case FP_EV_META:
			if (c->typed.type == FP_REQ_LOCAL_REF_INFO) {
				if (cmd_remote_info_print(
					    ev.u.meta.ref, ev.u.meta.commit,
					    ev.u.meta.metadata, c->req.show_ref,
					    c->req.show_commit,
					    c->req.show_metadata,
					    c->req.show_parent) != 0)
					print_error = true;
			}
			break;
		case FP_EV_OP_FINISHED:
			typed_bars_clear(&bars);
			exit_code = (int)ev.u.finished.status;
			if (exit_code != 0 && !said_error &&
			    ev.u.finished.error && *ev.u.finished.error)
				fpkg_errorf("%s", ev.u.finished.error);
			finished = true;
			break;
		default:
			break;
		}
		fp_event_free(&ev);
	}
	typed_bars_clear(&bars);
	if (c->typed.type == FP_REQ_RUN || c->typed.type == FP_REQ_ENTER)
		client_leave_raw_stdin();
	if (!finished) {
		fpkg_errorf("flatpkgd closed the connection before the "
			    "operation finished");
	}
	if (print_error && exit_code == 0) exit_code = 1;
	return exit_code;
}

static int typed_complete(typed_ctx_t* c, int exit_code) {
	// The world is the CLI's file, not the daemon's: after the rows have
	// been applied, the client writes its own state.
	if (exit_code == 0 && c->plan_world != NULL &&
	    state_write(c->fd, c->req_id + 1, "world", c->plan_world) != 0) {
		fpkg_errorf("the store changed, but the client state was not "
			    "written");
		exit_code = 1;
	}
	if (c->have_plan && c->plan_remove && c->plan.absent &&
	    !c->plan.had_work && exit_code == 0)
		exit_code = 1;
	return exit_code;
}

int client_try_typed(int argc, char* argv[]) {
	typed_ctx_t c;
	bool appstream, reported;
	int rc = -1;

	memset(&c, 0, sizeof(c));
	c.fd = -1;

	if (cli_parse(argc, argv, &c.req) != CLI_PROCEED) goto out;
	c.user = c.req.user;
	if (c.user)
		snprintf(c.user_socket, sizeof(c.user_socket), "%s",
			 c.req.user_socket);
	bool launch = cli_req_cmd(&c.req) == CMD_RUN ||
		      cli_req_cmd(&c.req) == CMD_ENTER;

	if (c.user) {
		if (user_store_path(c.store, sizeof(c.store)) != 0)
			c.store[0] = '\0';
		c.launch_via_root = launch;
	} else if (launch) {
		// flatpak's default: the per-user installation first, then the
		// system ones.  --system pins the system store.
		if (c.req.g.installation == NULL) {
			char ustore[PATH_MAX];

			if (user_store_path(ustore, sizeof(ustore)) == 0 &&
			    c.req.nops > 0) {
				char id[256], probe[PATH_MAX];

				// Bazaar spells the ref `app/id/arch/branch`; the
				// store path is keyed by the bare id.
				if (ostree_ref_id(c.req.ops[0], id,
						  sizeof(id)) == 0) {
					snprintf(probe, sizeof(probe),
						 "%s/app/%s", ustore, id);
					if (access(probe, F_OK) == 0)
						snprintf(c.store,
							 sizeof(c.store), "%s",
							 ustore);
				}
			}
		}
		c.launch_via_root = true;
	}
	if (cli_req_is_local(&c.req)) goto out;
	// A bundle simulation changes nothing, so it needs no daemon.
	if (cli_req_cmd(&c.req) == CMD_INSTALL && c.req.from != NULL &&
	    c.req.g.simulate) {
		fpkg_infof("(simulate: would install %s)", c.req.from);
		rc = 0;
		goto out;
	}
	c.plan_install =
		cli_req_cmd(&c.req) == CMD_INSTALL && c.req.from == NULL;
	c.plan_remove = cli_req_cmd(&c.req) == CMD_UNINSTALL;
	appstream = cli_req_cmd(&c.req) == CMD_UPDATE && c.req.appstream;
	c.plan_upgrade = !appstream && (cli_req_cmd(&c.req) == CMD_UPDATE ||
					cli_req_cmd(&c.req) == CMD_UPGRADE);
	if (appstream) {
		memset(&c.typed, 0, sizeof(c.typed));
		c.typed.type = FP_REQ_APPSTREAM;
		c.typed.u.appstream.remote =
			(char*)(c.req.remote ? c.req.remote : "");
		c.typed.u.appstream.arch =
			(char*)(c.req.run.arch ? c.req.run.arch : "");
	} else if (c.plan_install || c.plan_remove || c.plan_upgrade) {
		if ((c.plan_install || c.plan_remove) &&
		    (c.req.nops == 0 || c.req.nops > FP_APPLY_MAX)) {
			fpkg_errorf("too many refs for one operation");
			rc = 1;
			goto out;
		}
		memset(&c.typed, 0, sizeof(c.typed));
	} else if (!typed_request(&c.req, &c.typed, &c.owned, &reported)) {
		if (!reported)
			fpkg_errorf("'%s' cannot be sent to flatpkgd",
				    c.req.name);
		rc = 1;
		goto out;
	} else if (c.store[0] != '\0' && c.launch_via_root) {
		// Only the launch kinds may name the user installation; every
		// other request acts on the store its daemon already serves.
		c.typed.user_store = true;
	}

	// A run may carry descriptors the caller wants inherited. The list is
	// decided here, where the caller's table is; the descriptors ride on
	// the RUN frame.
	if (c.typed.type == FP_REQ_RUN) {
		if (forward_targets(c.fwd, &c.nfwd, c.fwlist,
				    sizeof(c.fwlist)) != 0) {
			rc = 1;
			goto out;
		}
		c.typed.u.run.forward = c.fwlist;
	}

	rc = typed_connect(&c);
	if (rc != 0) goto out;
	rc = typed_handshake(&c);
	if (rc != 0) goto out;
	if (c.typed.type == FP_REQ_RUN || c.typed.type == FP_REQ_ENTER) {
		rc = typed_send_stdio(&c);
		if (rc != 0) goto out;
	}
	if (c.plan_install) {
		rc = typed_resolve_refs(&c);
		if (rc != 0) goto out;
	}
	c.req_id = c.plan_install ? 4 : 3;
	if (!typed_make_plan(&c, &rc)) goto out;
	rc = typed_send_request(&c);
	if (rc != 0) goto out;
	rc = typed_complete(&c, typed_render(&c));

out:
	typed_ctx_free(&c);
	return rc;
}
