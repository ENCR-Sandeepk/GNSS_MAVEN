/*
 * Multi-threaded cross-platform HTTP server (Windows + Linux)
 * - Preserves all features from your original code:
 *   index.html serving, /logs, POST saving endpoints, logging, directories, update.flag, etc.
 * - Each client is handled in a detached thread.
 *
 * Build:
 *  Linux: gcc server_multi.c -o server_multi -pthread
 *  Windows (MSVC): cl server_multi.c /link Ws2_32.lib
 *  Windows (MinGW): gcc server_multi.c -o server_multi.exe -lws2_32 -lmswsock
 *
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <time.h>
#include <ctype.h>
#include <stdint.h>


#ifdef _WIN32
  #define WIN32_LEAN_AND_MEAN
  #include <winsock2.h>
  #include <ws2tcpip.h>
  #include <direct.h>
  #include <process.h> /* _beginthreadex if needed */ 
  #pragma comment(lib, "Ws2_32.lib")
  typedef SOCKET socket_t;
  #define close_socket(s) closesocket(s)
  #define THREAD_RETURN unsigned __stdcall
  #define THREAD_PARAM void *
#else
  #include <dirent.h>
  #include <sys/types.h>
  #include <sys/time.h>   /* struct timeval (SO_RCVTIMEO/SO_SNDTIMEO) */
  #include <sys/socket.h>
  #include <netinet/in.h>
  #include <arpa/inet.h>
  #include <unistd.h>
  #include <sys/stat.h>
  #include <fcntl.h>
  #include <pthread.h>
  #include <signal.h>
  typedef int socket_t;
  #define INVALID_SOCKET (-1)
  #define SOCKET_ERROR   (-1)
  #define close_socket(s) close(s)
  #define THREAD_RETURN void *
  #define THREAD_PARAM void *
#endif

#define PORT 8080
#define BACKLOG 5
#define WEB_DIR "./gnss/"           // Folder where index.html is located
#define CONFIG_DIR "./gnss/config/" // Config folder
#define LOG_DIR "./gnss/logs/"      // Log folder
#define LOG_FILE "./gnss/logs/log.txt"
#define UPDATE_FLAG "./gnss/config/update.flag"
#define BUFFER_SIZE 4096
#define UI_DIR      "./gnss/ui/"         // Folder for external CSS/JS assets
#define SERIAL_FILE "./gnss/.sys_cal.dat"

// ---- Admin credentials (compile-time, not changeable by customer) ----
#define ADMIN_USERNAME "admin"
#define ADMIN_PASSWORD "Encardio@2026"

// ---- Serial number encryption key (compile-time, hidden in firmware binary) ----
#define SERIAL_ENCRYPT_KEY "EncDite$ecR3tK#y!2026"
#define SERIAL_SIGNATURE_SEED 0xA5C3E1D7  // Used to generate tamper-detection signature

// prototypes
void handle_post(socket_t client_sock, const char *path, char *body);
void save_to_file(const char *filename, const char *data);
void ensure_dir(const char *path);
void get_timestamp(char *buf, size_t size);
void write_log(const char *message);
char *read_file_to_buffer(const char *path, size_t *len_out);
void serve_index(socket_t client);
void serve_logs(socket_t client);
void urldecode(char *src, char *dest);
void handle_client(socket_t client_sock);
THREAD_RETURN client_thread_func(THREAD_PARAM arg);
int check_basic_auth(const char *request);
void send_auth_required(socket_t client);
void serve_admin_page(socket_t client);
void serve_serial(socket_t client);
int base64_encode(const unsigned char *in, int in_len, char *out, int max_out);
void xor_encrypt_decrypt(const unsigned char *in, int in_len, unsigned char *out, const char *key);
uint32_t compute_signature(const char *serial, const char *key);
int encrypt_and_save_serial(const char *serial);
int load_and_decrypt_serial(char *serial_out, int max_len);
int is_serial_locked(void);




// ---- Base64 decode (for HTTP Basic Auth) ----
static const unsigned char b64_table[256] = {
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,62,64,64,64,63,
    52,53,54,55,56,57,58,59,60,61,64,64,64,64,64,64,
    64, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9,10,11,12,13,14,
    15,16,17,18,19,20,21,22,23,24,25,64,64,64,64,64,
    64,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,
    41,42,43,44,45,46,47,48,49,50,51,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,
    64,64,64,64,64,64,64,64,64,64,64,64,64,64,64,64
};

int base64_decode(const char *in, char *out, int max_out) {
    int len = 0;
    unsigned int buf = 0;
    int bits = 0;
    while (*in && *in != '=' && len < max_out - 1) {
        unsigned char c = b64_table[(unsigned char)*in++];
        if (c == 64) continue; // skip invalid chars
        buf = (buf << 6) | c;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[len++] = (char)((buf >> bits) & 0xFF);
        }
    }
    out[len] = '\0';
    return len;
}

// ---- Base64 encode ----
static const char b64_enc_table[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

int base64_encode(const unsigned char *in, int in_len, char *out, int max_out) {
    int i, j = 0;
    for (i = 0; i < in_len && j < max_out - 4; i += 3) {
        int remaining = in_len - i;
        unsigned int b0 = in[i];
        unsigned int b1 = (remaining > 1) ? in[i + 1] : 0;
        unsigned int b2 = (remaining > 2) ? in[i + 2] : 0;
        unsigned int triple = (b0 << 16) | (b1 << 8) | b2;

        out[j++] = b64_enc_table[(triple >> 18) & 0x3F];
        out[j++] = b64_enc_table[(triple >> 12) & 0x3F];
        out[j++] = (remaining > 1) ? b64_enc_table[(triple >> 6) & 0x3F] : '=';
        out[j++] = (remaining > 2) ? b64_enc_table[triple & 0x3F] : '=';
    }
    out[j] = '\0';
    return j;
}

// ---- XOR encrypt/decrypt (symmetric — same function for both) ----
void xor_encrypt_decrypt(const unsigned char *in, int in_len, unsigned char *out, const char *key) {
    int key_len = (int)strlen(key);
    for (int i = 0; i < in_len; i++) {
        out[i] = in[i] ^ (unsigned char)key[i % key_len];
    }
}

// ---- Keyed signature for tamper detection ----
// Simple hash: mixes serial bytes with key to produce a 32-bit signature.
// If someone edits the file, the signature won't match.
uint32_t compute_signature(const char *serial, const char *key) {
    uint32_t hash = SERIAL_SIGNATURE_SEED;
    int key_len = (int)strlen(key);
    for (int i = 0; serial[i]; i++) {
        hash ^= ((uint32_t)(unsigned char)serial[i]) << ((i % 4) * 8);
        hash = (hash << 7) | (hash >> 25); // rotate left
        hash += (uint32_t)(unsigned char)key[i % key_len];
        hash *= 0x5BD1E995; // mixing constant
    }
    return hash;
}

// ---- Encrypt serial and save to file ----
// File format: <Base64(XOR(serial))>:<8-hex-signature>\n
// Returns 1 on success, 0 on failure
int encrypt_and_save_serial(const char *serial) {
    int slen = (int)strlen(serial);

    // XOR encrypt
    unsigned char encrypted[256];
    if (slen > (int)sizeof(encrypted) - 1) return 0;
    xor_encrypt_decrypt((const unsigned char *)serial, slen, encrypted, SERIAL_ENCRYPT_KEY);

    // Base64 encode
    char b64[512];
    base64_encode(encrypted, slen, b64, sizeof(b64));

    // Compute signature on the ORIGINAL plaintext serial
    uint32_t sig = compute_signature(serial, SERIAL_ENCRYPT_KEY);

    // Write to file: "base64data:signature\n"
    FILE *fp = fopen(SERIAL_FILE, "w");
    if (!fp) return 0;
    fprintf(fp, "%s:%08X\n", b64, sig);
    fclose(fp);

    // On Windows, set hidden + system attributes so file is invisible in Explorer
    #ifdef _WIN32
    SetFileAttributesA(SERIAL_FILE, FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM);
    #endif

    return 1;
}

// ---- Load and decrypt serial from file ----
// Returns 1 if valid serial loaded, 0 if not found or tampered
int load_and_decrypt_serial(char *serial_out, int max_len) {
    size_t flen;
    char *data = read_file_to_buffer(SERIAL_FILE, &flen);
    if (!data) return 0;

    // Trim trailing whitespace/newline
    while (flen > 0 && (data[flen-1] == '\n' || data[flen-1] == '\r' || data[flen-1] == ' '))
        data[--flen] = '\0';

    // Split on ':'  —  format is "base64:signature"
    char *colon = strrchr(data, ':');
    if (!colon) { free(data); return 0; }
    *colon = '\0';
    const char *b64_part = data;
    const char *sig_hex = colon + 1;

    // Parse stored signature
    uint32_t stored_sig = 0;
    if (sscanf(sig_hex, "%8X", &stored_sig) != 1) { free(data); return 0; }

    // Base64 decode
    char decoded_enc[256];
    int dec_len = base64_decode(b64_part, decoded_enc, sizeof(decoded_enc));
    if (dec_len <= 0) { free(data); return 0; }

    // XOR decrypt
    unsigned char plaintext[256];
    xor_encrypt_decrypt((const unsigned char *)decoded_enc, dec_len, plaintext, SERIAL_ENCRYPT_KEY);
    plaintext[dec_len] = '\0';

    // Verify signature
    uint32_t computed_sig = compute_signature((const char *)plaintext, SERIAL_ENCRYPT_KEY);
    if (computed_sig != stored_sig) {
        free(data);
        return -1; // TAMPERED!
    }

    // Copy to output
    int copy_len = (dec_len < max_len - 1) ? dec_len : max_len - 1;
    memcpy(serial_out, plaintext, copy_len);
    serial_out[copy_len] = '\0';

    free(data);
    return 1;
}

// ---- Check if serial is already set (write-once lock) ----
// Returns 1 if locked (valid serial exists), 0 if not set, -1 if tampered
int is_serial_locked(void) {
    char serial[128];
    return load_and_decrypt_serial(serial, sizeof(serial));
}

// ---- HTTP request helpers ----
// Header names are case-insensitive in HTTP ("Content-Length", "content-length"),
// and there may be any number of spaces after the colon. Returns a pointer to the
// header value inside req (ends at \r or \n), or NULL. Looks only at the header
// block (between the request line and the empty line).
const char *find_header(const char *req, const char *name) {
    size_t n = strlen(name);
    const char *end = strstr(req, "\r\n\r\n");
    const char *p = strstr(req, "\r\n");          /* skip the request line */
    while (p && (!end || p < end)) {
        p += 2;
        if (strncmp(p, "\r\n", 2) == 0) break;     /* empty line: end of headers */
        size_t i = 0;
        while (i < n && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)name[i])) i++;
        if (i == n && p[n] == ':') {
            const char *v = p + n + 1;
            while (*v == ' ' || *v == '\t') v++;
            return v;
        }
        p = strstr(p, "\r\n");
    }
    return NULL;
}

// Read until the whole header block ("\r\n\r\n") has arrived - a client or the
// network may deliver it in several pieces. Returns the bytes read (0 = nothing),
// buf is always 0-terminated. Stops when buf is full or the socket times out.
int recv_request_head(socket_t s, char *buf, int cap) {
    int total = 0;
    buf[0] = '\0';
    while (total < cap - 1) {
        int r = recv(s, buf + total, cap - 1 - total, 0);
        if (r <= 0) break;
        total += r;
        buf[total] = '\0';
        if (strstr(buf, "\r\n\r\n")) break;
    }
    return total;
}

// Check HTTP Basic Auth header against admin credentials
// Returns 1 if authenticated, 0 if not
int check_basic_auth(const char *request) {
    const char *auth = find_header(request, "Authorization");
    if (!auth) return 0;
    if (strncmp(auth, "Basic ", 6) != 0 && strncmp(auth, "basic ", 6) != 0) return 0;

    auth += 6; // skip "Basic "
    while (*auth == ' ') auth++;
    char encoded[256];
    int i = 0;
    while (auth[i] && auth[i] != '\r' && auth[i] != '\n' && i < (int)sizeof(encoded) - 1) {
        encoded[i] = auth[i];
        i++;
    }
    encoded[i] = '\0';

    char decoded[256];
    base64_decode(encoded, decoded, sizeof(decoded));

    // decoded should be "username:password"
    char expected[256];
    snprintf(expected, sizeof(expected), "%s:%s", ADMIN_USERNAME, ADMIN_PASSWORD);

    return (strcmp(decoded, expected) == 0);
}

// Send 401 Unauthorized response (browser will show login dialog)
void send_auth_required(socket_t client) {
    const char *resp =
        "HTTP/1.1 401 Unauthorized\r\n"
        "WWW-Authenticate: Basic realm=\"Admin Panel\"\r\n"
        "Content-Type: text/html\r\n"
        "Content-Length: 42\r\n\r\n"
        "<html><body>401 - Unauthorized</body></html>";
    send(client, resp, (int)strlen(resp), 0);
}

// Serve the admin page for serial number management
void serve_admin_page(socket_t client) {
    const char *html =
        "<!DOCTYPE html><html><head>"
        "<meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
        "<title>Admin - Serial Number</title>"
        "<style>"
        "body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Arial,sans-serif;"
        "background:#f0f2f5;display:flex;justify-content:center;align-items:center;min-height:100vh;margin:0;}"
        ".card{background:white;border-radius:12px;box-shadow:0 4px 20px rgba(0,0,0,0.1);padding:40px;max-width:480px;width:90%;}"
        "h1{color:#333;font-size:22px;margin-bottom:8px;}"
        ".subtitle{color:#888;font-size:13px;margin-bottom:24px;}"
        "label{display:block;font-weight:600;color:#555;margin-bottom:6px;font-size:14px;}"
        "input[type=text]{width:100%;padding:12px;border:2px solid #ddd;border-radius:8px;font-size:16px;"
        "transition:border-color 0.2s;box-sizing:border-box;}"
        "input[type=text]:focus{border-color:#667eea;outline:none;}"
        "input:disabled{background:#f5f5f5;color:#999;cursor:not-allowed;}"
        ".btn{background:#667eea;color:white;border:none;padding:12px 28px;border-radius:8px;"
        "font-size:15px;cursor:pointer;margin-top:16px;width:100%;font-weight:600;}"
        ".btn:hover{background:#5a6fd6;}"
        ".btn:disabled{background:#ccc;cursor:not-allowed;}"
        ".status{margin-top:16px;padding:12px;border-radius:8px;font-size:14px;display:none;}"
        ".status.ok{background:#d4edda;color:#155724;display:block;}"
        ".status.err{background:#f8d7da;color:#721c24;display:block;}"
        ".status.warn{background:#fff3cd;color:#856404;display:block;}"
        ".current{background:#e8f4fd;padding:12px;border-radius:8px;margin-bottom:20px;font-size:14px;color:#0c5460;}"
        ".locked-badge{display:inline-block;background:#dc3545;color:white;padding:3px 10px;"
        "border-radius:12px;font-size:11px;font-weight:700;margin-left:8px;vertical-align:middle;}"
        ".unlocked-badge{display:inline-block;background:#28a745;color:white;padding:3px 10px;"
        "border-radius:12px;font-size:11px;font-weight:700;margin-left:8px;vertical-align:middle;}"
        "</style></head><body>"
        "<div class='card'>"
        "<h1>Device Serial Number <span id='badge'></span></h1>"
        "<p class='subtitle'>Admin access only &mdash; not visible to device users</p>"
        "<div class='current' id='cur'>Loading...</div>"
        "<form id='frm'>"
        "<label for='sn'>Serial Number</label>"
        "<input type='text' id='sn' name='serial' placeholder='e.g. GNSS-RB-20260001' required maxlength='64'/>"
        "<button class='btn' id='sbtn' type='submit'>Save Serial Number</button>"
        "</form>"
        "<div class='status' id='st'></div>"
        "</div>"
        "<script>"
        "var isLocked=false;"
        "function load(){fetch('/load_serial').then(r=>{"
        "if(r.status===200)return r.text();"
        "if(r.status===409)return r.text().then(t=>{throw{type:'tamper',msg:t}});"
        "throw{type:'none'};"
        "}).then(t=>{"
        "var s=t.trim();document.getElementById('cur').textContent='Current: '+s;"
        "document.getElementById('sn').value=s;"
        "isLocked=true;lockForm();"
        "}).catch(e=>{"
        "if(e&&e.type==='tamper'){"
        "document.getElementById('cur').innerHTML='<b style=color:red>WARNING: Serial file has been tampered with!</b>';"
        "document.getElementById('badge').innerHTML='<span class=locked-badge>TAMPERED</span>';"
        "document.getElementById('sn').disabled=true;document.getElementById('sbtn').disabled=true;"
        "}else{"
        "document.getElementById('cur').textContent='No serial number set yet.';"
        "document.getElementById('badge').innerHTML='<span class=unlocked-badge>OPEN</span>';"
        "}});}"
        "function lockForm(){"
        "document.getElementById('sn').disabled=true;"
        "document.getElementById('sbtn').disabled=true;"
        "document.getElementById('sbtn').textContent='LOCKED - Cannot Change';"
        "document.getElementById('badge').innerHTML='<span class=locked-badge>LOCKED</span>';"
        "var st=document.getElementById('st');"
        "st.className='status warn';st.textContent='Serial number is permanently set and cannot be changed.';}"
        "document.getElementById('frm').onsubmit=function(e){e.preventDefault();"
        "if(isLocked)return;"
        "var s=document.getElementById('sn').value.trim();if(!s)return;"
        "document.getElementById('sbtn').disabled=true;document.getElementById('sbtn').textContent='Saving...';"
        "fetch('/save_serial',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},"
        "body:'serial='+encodeURIComponent(s)}).then(r=>r.text().then(t=>({ok:r.ok,status:r.status,text:t})))"
        ".then(d=>{var st=document.getElementById('st');"
        "if(d.ok){st.className='status ok';st.textContent='Serial number saved and locked permanently!';"
        "isLocked=true;lockForm();load();}"
        "else if(d.status===403){st.className='status err';st.textContent=d.text;lockForm();}"
        "else{st.className='status err';st.textContent='Error: '+d.text;"
        "document.getElementById('sbtn').disabled=false;document.getElementById('sbtn').textContent='Save Serial Number';}});};load();"
        "</script></body></html>";

    char header[256];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/html; charset=utf-8\r\n"
             "Content-Length: %zu\r\n\r\n",
             strlen(html));
    send(client, header, (int)strlen(header), 0);
    send(client, html, (int)strlen(html), 0);
}

// Serve current serial number (GET /load_serial) — decrypts and verifies
void serve_serial(socket_t client) {
    char serial[128];
    int result = load_and_decrypt_serial(serial, sizeof(serial));

    if (result == 0) {
        // No serial file exists
        const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nNO_SERIAL";
        send(client, resp, (int)strlen(resp), 0);
    } else if (result == -1) {
        // File exists but was tampered with!
        const char *resp = "HTTP/1.1 409 Conflict\r\nContent-Type: text/plain\r\n\r\n"
                           "TAMPERED - Serial file integrity check failed!";
        send(client, resp, (int)strlen(resp), 0);
        write_log("WARNING: Serial number file tamper detected!");
    } else {
        // Valid serial — send decrypted plaintext to admin page
        size_t slen = strlen(serial);
        char header[256];
        snprintf(header, sizeof(header),
                 "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n", slen);
        send(client, header, (int)strlen(header), 0);
        send(client, serial, (int)slen, 0);
    }
}

/* =====================================================================
 *  Data-file download (UI: "Download Data")
 *    GET /list_data                      -> one line per CSV:  <state>\t<name>\t<bytes>\n
 *                                           state = current | pending | uploaded
 *    GET /download?dir=<state>&file=<n>  -> the CSV as an attachment
 *  Only the three data folders below are reachable, only *.csv names,
 *  and names containing '/', '\' or ".." are rejected.
 * ===================================================================== */
#define DATA_DIR_CURRENT  "./gnss/data_files/"                 /* file being written      */
#define DATA_DIR_PENDING  "./gnss/files_for_upload/"           /* waiting for FTP upload  */
#define DATA_DIR_UPLOADED "./gnss/files_for_upload/archive/"   /* uploaded (archive mode) */

/* send() may write only part of a large buffer; loop until everything is sent. */
static int send_all(socket_t s, const char *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int n = send(s, buf + sent, (int)(len - sent), 0);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

static int is_csv_name(const char *n) {
    size_t l = strlen(n);
    if (l < 5) return 0;
    const char *e = n + l - 4;
    return e[0] == '.' && tolower((unsigned char)e[1]) == 'c'
        && tolower((unsigned char)e[2]) == 's' && tolower((unsigned char)e[3]) == 'v';
}

static int safe_data_name(const char *n) {
    /* letters, digits and . _ - only: also keeps the name safe inside Content-Disposition */
    for (const char *p = n; *p; p++)
        if (!isalnum((unsigned char)*p) && *p != '.' && *p != '_' && *p != '-') return 0;
    return n[0] != '\0' && !strstr(n, "..") && !strchr(n, '/') && !strchr(n, '\\') && is_csv_name(n);
}

/* growable text buffer: the archive can hold thousands of files, so no fixed cap */
typedef struct { char *buf; size_t len, cap; } textbuf;

static void tb_append(textbuf *t, const char *s) {
    size_t n = strlen(s);
    if (t->len + n + 1 > t->cap) {
        size_t nc = t->cap ? t->cap : 4096;
        while (t->len + n + 1 > nc) nc *= 2;
        char *nb = realloc(t->buf, nc);
        if (!nb) return;
        t->buf = nb;
        t->cap = nc;
    }
    memcpy(t->buf + t->len, s, n + 1);
    t->len += n;
}

typedef struct { char name[256]; unsigned long long size; } datafile;

static int datafile_cmp_desc(const void *a, const void *b) {
    return strcmp(((const datafile *)b)->name, ((const datafile *)a)->name);   /* newest first */
}

/* Append "<state>\t<name>\t<size>\n" for every CSV in dir, newest first. */
static void list_data_dir(textbuf *out, const char *dir, const char *state) {
    datafile *files = NULL;
    size_t count = 0, cap = 0;

#ifdef _WIN32
    char pattern[512];
    snprintf(pattern, sizeof(pattern), "%s*.csv", dir);
    WIN32_FIND_DATAA ffd;
    HANDLE h = FindFirstFileA(pattern, &ffd);
    if (h != INVALID_HANDLE_VALUE) {
        do {
            if (ffd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
            if (!safe_data_name(ffd.cFileName)) continue;
            if (count == cap) {
                size_t nc = cap ? cap * 2 : 64;
                datafile *nf = realloc(files, nc * sizeof(datafile));
                if (!nf) break;
                files = nf; cap = nc;
            }
            snprintf(files[count].name, sizeof(files[count].name), "%s", ffd.cFileName);
            files[count].size = ((unsigned long long)ffd.nFileSizeHigh << 32) | ffd.nFileSizeLow;
            count++;
        } while (FindNextFileA(h, &ffd));
        FindClose(h);
    }
#else
    DIR *d = opendir(dir);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (!safe_data_name(de->d_name)) continue;
            char full[768];
            snprintf(full, sizeof(full), "%s%s", dir, de->d_name);
            struct stat st;
            if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
            if (count == cap) {
                size_t nc = cap ? cap * 2 : 64;
                datafile *nf = realloc(files, nc * sizeof(datafile));
                if (!nf) break;
                files = nf; cap = nc;
            }
            snprintf(files[count].name, sizeof(files[count].name), "%s", de->d_name);
            files[count].size = (unsigned long long)st.st_size;
            count++;
        }
        closedir(d);
    }
#endif

    if (count > 1) qsort(files, count, sizeof(datafile), datafile_cmp_desc);
    for (size_t i = 0; i < count; i++) {
        char line[320];
        snprintf(line, sizeof(line), "%s\t%s\t%llu\n", state, files[i].name, files[i].size);
        tb_append(out, line);
    }
    free(files);
}

void serve_data_list(socket_t client) {
    textbuf t = {0};
    tb_append(&t, "");                       /* guarantees a valid (possibly empty) buffer */
    list_data_dir(&t, DATA_DIR_CURRENT,  "current");
    list_data_dir(&t, DATA_DIR_PENDING,  "pending");
    list_data_dir(&t, DATA_DIR_UPLOADED, "uploaded");

    char header[256];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/plain; charset=utf-8\r\n"
             "Cache-Control: no-store\r\n"
             "Content-Length: %zu\r\n\r\n", t.len);
    send_all(client, header, strlen(header));
    if (t.len) send_all(client, t.buf, t.len);
    free(t.buf);
}

/* query = "dir=<state>&file=<name>" (text after "/download?") */
void serve_data_download(socket_t client, const char *query) {
    char dirKey[16] = {0}, enc[256] = {0}, file[256] = {0};
    if (sscanf(query, "dir=%15[^&]&file=%255[^ &]", dirKey, enc) != 2) {
        const char *r = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\nBad request";
        send(client, r, (int)strlen(r), 0);
        return;
    }
    urldecode(enc, file);

    const char *base = NULL;
    if (strcmp(dirKey, "current") == 0)       base = DATA_DIR_CURRENT;
    else if (strcmp(dirKey, "pending") == 0)  base = DATA_DIR_PENDING;
    else if (strcmp(dirKey, "uploaded") == 0) base = DATA_DIR_UPLOADED;

    if (!base || !safe_data_name(file)) {
        const char *r = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nForbidden";
        send(client, r, (int)strlen(r), 0);
        return;
    }

    char path[512];
    snprintf(path, sizeof(path), "%s%s", base, file);
    size_t len = 0;
    char *data = read_file_to_buffer(path, &len);
    if (!data) {
        const char *r = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nFile not found (it may have just been uploaded or moved)";
        send(client, r, (int)strlen(r), 0);
        return;
    }

    char header[512];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/csv; charset=utf-8\r\n"
             "Content-Disposition: attachment; filename=\"%s\"\r\n"
             "Cache-Control: no-store\r\n"
             "Content-Length: %zu\r\n\r\n", file, len);
    if (send_all(client, header, strlen(header)) == 0 && len > 0)
        send_all(client, data, len);
    free(data);
}

void view_log_file(socket_t client, const char *filename) {
    char path[512];
    snprintf(path, sizeof(path), "%s%s", LOG_DIR, filename);

    size_t len;
    char *data = read_file_to_buffer(path, &len);

    if (!data) {
        const char *resp = "HTTP/1.1 404 Not Found\r\n\r\nFile not found";
        send(client, resp, (int)strlen(resp), 0);
        return;
    }

    char header[256];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/plain\r\n"
             "Content-Length: %zu\r\n\r\n",
             len);

    send(client, header, (int)strlen(header), 0);
    send(client, data, (int)len, 0);
    free(data);
}


void list_log_files(socket_t client, const char *type) {

    /* Collect matching file names with their modification times, then sort
     * newest-first so the latest log appears at the top of the list. */
    struct logEntry {
        char name[256];
        time_t modTime;
    } entries[256];
    int count = 0;

#ifdef _WIN32
    /* ---- Windows version: use FindFirstFileA ---- */

    char searchPath[512];
    snprintf(searchPath, sizeof(searchPath), "%s*.*", LOG_DIR);

    WIN32_FIND_DATAA ffd;
    HANDLE hFind = FindFirstFileA(searchPath, &ffd);
    if (hFind == INVALID_HANDLE_VALUE) {
        const char *resp = "HTTP/1.1 500 Internal Error\r\n\r\nCannot open log folder";
        send(client, resp, (int)strlen(resp), 0);
        return;
    }

    do {
        if (ffd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
            continue;

        if (strcmp(type, "server") == 0) {
            if (!strstr(ffd.cFileName, "server_log_")) continue;
        } else if (strcmp(type, "log") == 0) {
            if (!strstr(ffd.cFileName, "log-")) continue;
        } else continue;

        if (count >= 256) break;
        snprintf(entries[count].name, sizeof(entries[count].name), "%s", ffd.cFileName);

        ULARGE_INTEGER ull;
        ull.LowPart  = ffd.ftLastWriteTime.dwLowDateTime;
        ull.HighPart = ffd.ftLastWriteTime.dwHighDateTime;
        entries[count].modTime = (time_t)((ull.QuadPart - 116444736000000000ULL) / 10000000ULL);

        count++;

    } while (FindNextFileA(hFind, &ffd));

    FindClose(hFind);

#else
    /* ---- Linux version: use opendir/readdir ---- */

    DIR *d = opendir(LOG_DIR);
    if (!d) {
        const char *resp = "HTTP/1.1 500 Internal Error\r\n\r\nCannot open log folder";
        send(client, resp, (int)strlen(resp), 0);
        return;
    }

    struct dirent *dir;
    while ((dir = readdir(d)) != NULL) {

        if (strcmp(type, "server") == 0) {
            if (!strstr(dir->d_name, "server_log_")) continue;
        } else if (strcmp(type, "log") == 0) {
            if (!strstr(dir->d_name, "log-")) continue;
        } else continue;

        if (count >= 256) break;
        snprintf(entries[count].name, sizeof(entries[count].name), "%s", dir->d_name);

        char fullpath[512];
        snprintf(fullpath, sizeof(fullpath), "%s%s", LOG_DIR, dir->d_name);
        struct stat st;
        entries[count].modTime = (stat(fullpath, &st) == 0) ? st.st_mtime : 0;

        count++;
    }
    closedir(d);

#endif

    /* Sort newest-first (descending modification time) */
    for (int i = 0; i < count - 1; i++) {
        for (int j = i + 1; j < count; j++) {
            if (entries[i].modTime < entries[j].modTime) {
                struct logEntry tmp = entries[i];
                entries[i] = entries[j];
                entries[j] = tmp;
            }
        }
    }

    /* Build the HTML list in sorted order */
    char html[32768];
    strcpy(html, "<html><body><h2>Available Logs</h2><ul>");

    for (int i = 0; i < count; i++) {
        char line[512];
        snprintf(line, sizeof(line),
                 "<li><a href=\"/view?file=%s\">%s</a></li>",
                 entries[i].name, entries[i].name);
        if (strlen(html) + strlen(line) < sizeof(html) - 32)
            strcat(html, line);
    }

    strncat(html, "</ul></body></html>", sizeof(html) - strlen(html) - 1);

    char header[256];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/html\r\n"
             "Content-Length: %zu\r\n\r\n",
             strlen(html));

    send(client, header, (int)strlen(header), 0);
    send(client, html, (int)strlen(html), 0);
}



void get_daily_log_filename(char *out, size_t size) {
    time_t now = time(NULL);
#ifdef _WIN32
    struct tm *t = localtime(&now);      // Windows: per-thread static buffer (safe)
#else
    struct tm tmv;
    struct tm *t = localtime_r(&now, &tmv);  // POSIX: thread-safe
#endif
    if (t) strftime(out, size, LOG_DIR "server_log_%Y-%m-%d.txt", t);
    else   snprintf(out, size, LOG_DIR "server_log_unknown.txt");
}
void cleanup_old_logs() {
    struct logFileInfo {
        char name[512];
        time_t modTime;
    } files[256];

    int count = 0;

#ifdef _WIN32
    WIN32_FIND_DATAA ffd;
    HANDLE hFind = FindFirstFileA(LOG_DIR "server_log_*.txt", &ffd);
    if (hFind == INVALID_HANDLE_VALUE) return;

    do {
        if (!(ffd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
            if (count >= 256) break;
            snprintf(files[count].name, sizeof(files[count].name), "%s%s", LOG_DIR, ffd.cFileName);

            FILETIME ft = ffd.ftLastWriteTime;
            ULARGE_INTEGER ull;
            ull.LowPart  = ft.dwLowDateTime;
            ull.HighPart = ft.dwHighDateTime;
            files[count].modTime = (time_t)((ull.QuadPart - 116444736000000000ULL) / 10000000ULL);

            count++;
        }
    } while (FindNextFileA(hFind, &ffd));
    FindClose(hFind);

#else
    DIR *d = opendir(LOG_DIR);
    if (!d) return;
    struct dirent *dir;

    while ((dir = readdir(d)) != NULL) {
        if (strstr(dir->d_name, "server_log_") && strstr(dir->d_name, ".txt")) {
            if (count >= 256) break;
            snprintf(files[count].name, sizeof(files[count].name), "%s%s", LOG_DIR, dir->d_name);

            struct stat st;
            stat(files[count].name, &st);
            files[count].modTime = st.st_mtime;

            count++;
        }
    }
    closedir(d);
#endif

    if (count <= 31) return;

    // Sort by time (newest first)
    for (int i = 0; i < count - 1; i++) {
        for (int j = i + 1; j < count; j++) {
            if (files[i].modTime < files[j].modTime) {
                struct logFileInfo tmp = files[i];
                files[i] = files[j];
                files[j] = tmp;
            }
        }
    }

    // Delete all after first 31
    for (int i = 31; i < count; i++) {
        remove(files[i].name);
    }
}


void write_log(const char *message) {
    ensure_dir(LOG_DIR);

    char logfile[512];
    get_daily_log_filename(logfile, sizeof(logfile));

    FILE *fp = fopen(logfile, "a");
    if (!fp) return;

    char ts[64];
    get_timestamp(ts, sizeof(ts));
    fprintf(fp, "[%s] %s\n", ts, message);
    fclose(fp);

    cleanup_old_logs();  // auto-clean daily
}

  



// Helper: Ensure directory exists (works for intermediate paths)
void ensure_dir(const char *path) {
    char tmp[512];
    snprintf(tmp, sizeof(tmp), "%s", path);
    size_t len = strlen(tmp);
    if (len == 0) return;
    if (tmp[len - 1] == '/' || tmp[len - 1] == '\\') tmp[len - 1] = '\0';

    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/' || *p == '\\') {
#ifdef _WIN32
            char prev = *p;
            *p = '\0';
            _mkdir(tmp);
            *p = prev;
#else
            char prev = *p;
            *p = '\0';
            mkdir(tmp, 0755);
            *p = prev;
#endif
        }
    }
#ifdef _WIN32
    _mkdir(tmp);
#else
    mkdir(tmp, 0755);
#endif
}

// Helper: timestamp
void get_timestamp(char *buf, size_t size) {
    time_t now = time(NULL);
#ifdef _WIN32
    struct tm *t = localtime(&now);      // Windows: per-thread static buffer (safe)
#else
    struct tm tmv;
    struct tm *t = localtime_r(&now, &tmv);  // POSIX: thread-safe
#endif
    if (t) strftime(buf, size, "%Y-%m-%d %H:%M:%S", t);
    else snprintf(buf, size, "unknown-time");
}



// URL decode
void urldecode(char *src, char *dest) {
    char a, b;
    while (*src) {
        if ((*src == '%') && (a = src[1]) && (b = src[2]) && (isxdigit((unsigned char)a) && isxdigit((unsigned char)b))) {
            a = (a >= 'a') ? a - 'a' + 10 : (a >= 'A') ? a - 'A' + 10 : a - '0';
            b = (b >= 'a') ? b - 'a' + 10 : (b >= 'A') ? b - 'A' + 10 : b - '0';
            *dest++ = 16 * a + b;
            src += 3;
        } else if (*src == '+') {
            *dest++ = ' ';
            src++;
        } else {
            *dest++ = *src++;
        }
    }
    *dest = '\0';
}

// Read file into memory
char *read_file_to_buffer(const char *path, size_t *len_out) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    if (fseek(fp, 0, SEEK_END) != 0) { fclose(fp); return NULL; }
    long len = ftell(fp);
    if (len < 0) { fclose(fp); return NULL; }
    rewind(fp);

    char *buffer = malloc((size_t)len ? (size_t)len : 1);
    if (!buffer) { fclose(fp); return NULL; }
    size_t read_len = fread(buffer, 1, (size_t)len, fp);
    fclose(fp);
    *len_out = read_len;
    return buffer;
}

// Serve index.html
void serve_index(socket_t client) {
    size_t html_len;
    char *html = read_file_to_buffer(WEB_DIR "index.html", &html_len);
    if (!html) {
        const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\n404 - index.html not found";
        send(client, resp, (int)strlen(resp), 0);
        return;
    }

    char header[256];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/html; charset=utf-8\r\n"
             "Content-Length: %zu\r\n\r\n",
             html_len);
    send(client, header, (int)strlen(header), 0);
    send(client, html, (int)html_len, 0);
    free(html);
}

// Serve logs
void serve_logs(socket_t client) {
    size_t len;
    char *data = read_file_to_buffer(LOG_FILE, &len);
    if (!data) {
        const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nNo log file found.";
        send(client, resp, (int)strlen(resp), 0);
        return;
    }

    char header[256];
    snprintf(header, sizeof(header),
             "HTTP/1.1 200 OK\r\n"
             "Content-Type: text/plain; charset=utf-8\r\n"
             "Content-Length: %zu\r\n\r\n",
             len);
    send(client, header, (int)strlen(header), 0);
    send(client, data, (int)len, 0);
    free(data);
}

// Save data to file and mark update flag
void save_to_file(const char *filename, const char *data) {
    ensure_dir(CONFIG_DIR);
    FILE *fp = fopen(filename, "w");
    if (!fp) {
        perror("fopen failed");
        write_log("Error opening config file for writing");
        return;
    }
    fprintf(fp, "%s\n", data);
    fclose(fp);

    FILE *flag = fopen(UPDATE_FLAG, "w");
    if (flag) {
        char ts[64];
        get_timestamp(ts, sizeof(ts));
        fprintf(flag, "UPDATED: %s\n", ts);
        fclose(flag);
    }
    char msg[256];
    snprintf(msg, sizeof(msg), "Updated config file: %s", filename);
    write_log(msg);
}

/* Copy the value of "key" from an already-decoded "a=1&b=2" form body. Empty if absent. */
static void form_value(const char *form, const char *key, char *out, size_t out_size) {
    size_t klen = strlen(key);
    const char *p = form;
    out[0] = '\0';
    while (p && *p) {
        if (strncmp(p, key, klen) == 0 && p[klen] == '=') {
            const char *v = p + klen + 1;
            size_t n = strcspn(v, "&\r\n");
            if (n >= out_size) n = out_size - 1;
            memcpy(out, v, n);
            out[n] = '\0';
            return;
        }
        p = strchr(p, '&');
        if (p) p++;
    }
}

/* Strict dotted-quad IPv4 (digits and dots only, each part 0..255). */
static int valid_ipv4(const char *s) {
    int parts = 0;
    const char *p = s;
    if (!s || !*s || strlen(s) > 15) return 0;
    while (parts < 4) {
        int v = 0, digits = 0;
        if (!isdigit((unsigned char)*p)) return 0;
        while (isdigit((unsigned char)*p)) {
            v = v * 10 + (*p - '0');
            if (++digits > 3 || v > 255) return 0;
            p++;
        }
        parts++;
        if (parts < 4) {
            if (*p != '.') return 0;
            p++;
        }
    }
    return *p == '\0';
}

/* Contiguous subnet mask between /8 and /30. */
static int valid_netmask(const char *s) {
    unsigned int a, b, c, d;
    if (!valid_ipv4(s) || sscanf(s, "%u.%u.%u.%u", &a, &b, &c, &d) != 4) return 0;
    unsigned int m = (a << 24) | (b << 16) | (c << 8) | d;
    int prefix = 0;
    while (prefix < 32 && (m & (0x80000000u >> prefix))) prefix++;
    if (prefix < 32 && (m << prefix) != 0) return 0;
    return prefix >= 8 && prefix <= 30;
}

/* Raw (still URL-encoded) value of key in "k1=v1&k2=v2"; "" if absent. */
static void raw_form_value(const char *data, const char *key, char *out, size_t size)
{
    size_t klen = strlen(key);
    const char *p = data;
    out[0] = '\0';
    while (p && *p) {
        if (strncmp(p, key, klen) == 0 && p[klen] == '=') {
            size_t n = strcspn(p + klen + 1, "&\r\n");
            if (n >= size) n = size - 1;
            memcpy(out, p + klen + 1, n);
            out[n] = '\0';
            return;
        }
        p = strchr(p, '&');
        if (p) p++;
    }
}

/* Percent-encode everything except letters, digits and -._~ */
static void urlencode_value(const char *in, char *out, size_t size)
{
    static const char hex[] = "0123456789ABCDEF";
    size_t j = 0;
    for (; *in && j + 4 < size; in++) {
        unsigned char c = (unsigned char)*in;
        if (isalnum(c) || c == '-' || c == '.' || c == '_' || c == '~') {
            out[j++] = (char)c;
        } else {
            out[j++] = '%';
            out[j++] = hex[c >> 4];
            out[j++] = hex[c & 15];
        }
    }
    out[j] = '\0';
}

// Handle POST
void handle_post(socket_t client_sock, const char *path, char *body) {
    char decoded[BUFFER_SIZE];
    urldecode(body, decoded);

    if (strcmp(path, "/save_gnss_receiver_settings") == 0) {
        save_to_file(CONFIG_DIR "save_gnss_receiver_settings.txt", decoded);
    } else if (strcmp(path, "/save_ipport") == 0) {
        save_to_file(CONFIG_DIR "ipport.txt", decoded);
    } else if (strcmp(path, "/save_password") == 0) {
        save_to_file(CONFIG_DIR "password.txt", decoded);
    } else if (strcmp(path, "/save_wifi") == 0) {
        /*
         * Internet via Wi-Fi: "wifiSSID=<enc>&wifiPassword=<enc>" (raw body).
         * Empty SSID = Wi-Fi internet off. Empty password with the same SSID =
         * keep the saved password. Stored URL-encoded (wifi_connect decodes it),
         * so '&' or '=' in a password cannot break the file.
         */
        char enc[256], ssid[256] = {0}, pass[256] = {0};   /* decoded <= encoded length: no overflow */
        raw_form_value(body, "wifiSSID", enc, sizeof(enc));
        urldecode(enc, ssid);
        raw_form_value(body, "wifiPassword", enc, sizeof(enc));
        urldecode(enc, pass);

        if (ssid[0] && !pass[0]) {             /* keep the saved password for the same network */
            char old[1024] = {0};
            FILE *of = fopen(CONFIG_DIR "wifi_setting.txt", "r");
            if (of) {
                size_t n = fread(old, 1, sizeof(old) - 1, of);
                old[n] = '\0';
                fclose(of);
                char old_ssid[256] = {0};
                raw_form_value(old, "wifiSSID", enc, sizeof(enc));
                urldecode(enc, old_ssid);
                if (strcmp(old_ssid, ssid) == 0) {
                    raw_form_value(old, "wifiPassword", enc, sizeof(enc));
                    urldecode(enc, pass);
                }
            }
        }

        size_t sl = strlen(ssid), pl = strlen(pass);
        int ok = (sl <= 32) && (pl == 0 || (pl >= 8 && pl <= 63));
        for (size_t i = 0; ok && i < sl; i++)
            if ((unsigned char)ssid[i] < 0x20 || (unsigned char)ssid[i] > 0x7E) ok = 0;
        for (size_t i = 0; ok && i < pl; i++)
            if ((unsigned char)pass[i] < 0x20 || (unsigned char)pass[i] > 0x7E) ok = 0;
        if (!ok) {
            const char *resp = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\n"
                               "Wi-Fi name must be 1-32 characters and password 8-63 characters (or empty for an open network)";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }

        char ssid_enc[512], pass_enc[512];
        urlencode_value(ssid, ssid_enc, sizeof(ssid_enc));
        urlencode_value(pass, pass_enc, sizeof(pass_enc));
        ensure_dir(CONFIG_DIR);
        FILE *fp = fopen(CONFIG_DIR "wifi_setting.txt", "w");      /* no update.flag: not a GNSS setting */
        if (!fp) {
            const char *resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nCannot write wifi_setting.txt";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
        fprintf(fp, "wifiSSID=%s&wifiPassword=%s\n", ssid_enc, pass_enc);
        fclose(fp);
        write_log(sl ? "Internet via Wi-Fi network changed from the web UI" : "Internet via Wi-Fi turned off from the web UI");
    } else if (strcmp(path, "/save_ip_setting") == 0) {
        /*
         * Ethernet IP settings: "ip=..&port=2000&mask=..&gw=..&dns=.."
         * Written to ip_setting.txt, which is what /opt/gnss/ip_manager (root) reads.
         * ip-manager-apply.path notices the change and applies it to eth0, then
         * ip_manager itself updates ip_port.txt and restarts gnss.service.
         * Every value is validated here (digits/dots only) because ip_manager
         * builds root shell commands from them.
         */
        char ip_val[64] = {0}, mask_val[64] = {0}, gw_val[64] = {0}, dns_val[64] = {0};
        form_value(decoded, "ip", ip_val, sizeof(ip_val));
        form_value(decoded, "mask", mask_val, sizeof(mask_val));
        form_value(decoded, "gw", gw_val, sizeof(gw_val));
        form_value(decoded, "dns", dns_val, sizeof(dns_val));
        if (mask_val[0] == '\0') snprintf(mask_val, sizeof(mask_val), "255.255.255.0");

        const char *err = NULL;
        if (!valid_ipv4(ip_val)) err = "Invalid IP address";
        else if (!valid_netmask(mask_val)) err = "Invalid subnet mask";
        else if (gw_val[0] && !valid_ipv4(gw_val)) err = "Invalid gateway";
        else if (dns_val[0] && !valid_ipv4(dns_val)) err = "Invalid DNS server";
        if (err) {
            char resp[160];
            snprintf(resp, sizeof(resp), "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\n%s", err);
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }

        ensure_dir(CONFIG_DIR);
        FILE *fp = fopen(CONFIG_DIR "ip_setting.txt", "w");      /* no update.flag: ip_manager restarts gnss */
        if (!fp) {
            const char *resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nCannot write ip_setting.txt";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
        fprintf(fp, "%s:2000\nnetmask=%s\ngateway=%s\ndns=%s\n", ip_val, mask_val, gw_val, dns_val);
        fclose(fp);

        char msg[256];
        snprintf(msg, sizeof(msg), "Ethernet IP settings saved: %s mask %s gw %s dns %s",
                 ip_val, mask_val, gw_val[0] ? gw_val : "-", dns_val[0] ? dns_val : "-");
        write_log(msg);
    } else if (strcmp(path, "/save_hotspot") == 0) {
        /*
         * Hotspot password: "password=<url-encoded>". Parsed from the RAW body (a
         * password may contain '&' or '='), then URL-decoded and validated as a
         * WPA2 passphrase (8-63 printable characters, so no newline can reach
         * hostapd.conf). Saved to hotspot.txt; hotspot-apply.path applies it.
         */
        char enc[256] = {0}, pass[256] = {0};
        const char *p = body;
        while (p && *p) {
            if (strncmp(p, "password=", 9) == 0) {
                size_t n = strcspn(p + 9, "&\r\n");
                if (n >= sizeof(enc)) n = sizeof(enc) - 1;
                memcpy(enc, p + 9, n);
                enc[n] = '\0';
                break;
            }
            p = strchr(p, '&');
            if (p) p++;
        }
        urldecode(enc, pass);

        size_t plen = strlen(pass);
        int ok = (plen >= 8 && plen <= 63);
        for (size_t i = 0; ok && i < plen; i++)
            if ((unsigned char)pass[i] < 0x20 || (unsigned char)pass[i] > 0x7E) ok = 0;
        if (!ok) {
            const char *resp = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\n"
                               "Password must be 8-63 characters (letters, digits, symbols; no special characters like accents)";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }

        ensure_dir(CONFIG_DIR);
        FILE *fp = fopen(CONFIG_DIR "hotspot.txt", "w");          /* no update.flag: not a GNSS setting */
        if (!fp) {
            const char *resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nCannot write hotspot.txt";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
        fprintf(fp, "password=%s\n", pass);
        fclose(fp);
        write_log("Wi-Fi hotspot password changed from the web UI");
    } else if (strcmp(path, "/update_request") == 0) {
        /*
         * OTA: "action=check", "action=install" or "action=install_file"
         * (install the files sent to /upload_update). Only these words are
         * written to update_request.txt; gnss-updater-request.path (root) starts
         * /opt/gnss-update/gnss-updater, which accepts nothing else.
         */
        char act[32] = {0};
        form_value(decoded, "action", act, sizeof(act));
        if (strcmp(act, "check") != 0 && strcmp(act, "install") != 0
                && strcmp(act, "install_file") != 0) {
            const char *resp = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\nUnknown update action";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
        ensure_dir(CONFIG_DIR);
        FILE *fp = fopen(CONFIG_DIR "update_request.txt", "w");    /* no update.flag: not a GNSS setting */
        if (!fp) {
            const char *resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nCannot write update_request.txt";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
        fprintf(fp, "action=%s\n", act);
        fclose(fp);
        write_log(strcmp(act, "install") == 0 ? "Software update: install requested from the web UI"
                  : strcmp(act, "install_file") == 0 ? "Software update: install from uploaded files requested from the web UI"
                                              : "Software update: check requested from the web UI");
    } else if (strcmp(path, "/save_serial") == 0) {
        // ---- WRITE-ONCE CHECK: If serial already exists and is valid, REJECT ----
        int lock_status = is_serial_locked();
        if (lock_status == 1) {
            write_log("Rejected attempt to overwrite locked serial number");
            const char *resp = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\n"
                               "Serial number is already set and LOCKED. Cannot be changed.";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
        if (lock_status == -1) {
            write_log("WARNING: Tampered serial file detected during save attempt");
            // Allow overwrite of tampered file — admin is re-setting it
        }

        // Extract just the serial value from "serial=XXXXX"
        char *serial_val = strstr(decoded, "serial=");
        if (serial_val) {
            serial_val += 7; // skip "serial="
            char *amp = strchr(serial_val, '&');
            if (amp) *amp = '\0';
        } else {
            serial_val = decoded;
        }

        // Encrypt and save
        if (encrypt_and_save_serial(serial_val)) {
            char msg[256];
            snprintf(msg, sizeof(msg), "Serial number set and LOCKED: %s", serial_val);
            write_log(msg);
        } else {
            write_log("Error: Failed to encrypt/save serial number");
            const char *resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\n"
                               "Failed to save serial number";
            send(client_sock, resp, (int)strlen(resp), 0);
            return;
        }
    } else {
        const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nUnknown endpoint";
        send(client_sock, resp, (int)strlen(resp), 0);
        return;
    }

    const char *resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nConfiguration saved successfully!";
    send(client_sock, resp, (int)strlen(resp), 0);
}



// Handle a connected client (single request-response)
/* ---- OTA "Install from files" (when the update server cannot be reached) ----
 * POST /upload_update?file=<name>   body = the raw file, Content-Length required.
 * Only the 3 files of one release are accepted: manifest.txt, manifest.txt.sig and
 * gnss_update_<version>.tar.gz. They are streamed to gnss/config/ota_upload/
 * (written as <name>.part, renamed when complete). NOTHING is installed here: the
 * root updater checks the signature, version and checksum when the page then
 * sends action=install_file to /update_request. */
#define OTA_UPLOAD_DIR CONFIG_DIR "ota_upload/"
#define OTA_UPLOAD_MAX (64L * 1024 * 1024)

static int ota_upload_name_ok(const char *n, long *max) {
    size_t len = strlen(n);
    if (strcmp(n, "manifest.txt") == 0 || strcmp(n, "manifest.txt.sig") == 0) {
        *max = 65536;
        return 1;
    }
    if (len > 19 && len < 64 && strncmp(n, "gnss_update_", 12) == 0
            && strcmp(n + len - 7, ".tar.gz") == 0) {
        for (size_t i = 12; i < len - 7; i++)
            if (!isdigit((unsigned char)n[i]) && n[i] != '.') return 0;
        *max = OTA_UPLOAD_MAX;
        return 1;
    }
    return 0;
}

static void send_text_status(socket_t s, const char *status, const char *msg) {
    char resp[600];
    int n = snprintf(resp, sizeof(resp),
                     "HTTP/1.1 %s\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n"
                     "Content-Length: %lu\r\n\r\n%s", status, (unsigned long)strlen(msg), msg);
    if (n > 0) send_all(s, resp, (size_t)(n < (int)sizeof(resp) ? n : (int)sizeof(resp) - 1));
}

/* read and throw away up to max_bytes of a refused body, so the browser gets the
   answer (closing with unread data makes the browser see "connection reset") */
static void drain_body(socket_t s, long n, long max_bytes) {
    char tmp[4096];
    if (n > max_bytes) n = max_bytes;
    while (n > 0) {
        int r = recv(s, tmp, (int)(n > (long)sizeof(tmp) ? (long)sizeof(tmp) : n), 0);
        if (r <= 0) break;
        n -= r;
    }
}

void handle_upload(socket_t s, const char *path, char *buffer, int bytes_received) {
    char name[80] = {0}, part[200], final_name[200], msg[200];
    long max = 0;
    const char *q = strstr(path, "?file=");
    if (q) snprintf(name, sizeof(name), "%s", q + 6);
    char *amp = strchr(name, '&');
    if (amp) *amp = '\0';
    if (!ota_upload_name_ok(name, &max)) {
        send_text_status(s, "400 Bad Request", "This file name is not allowed");
        return;
    }
    const char *cl = find_header(buffer, "Content-Length");
    long len = cl ? atol(cl) : -1;
    if (len <= 0 || len > max) {
        if (max >= 1048576) snprintf(msg, sizeof(msg), "%s is empty or too big (max %ld MB)", name, max / 1048576);
        else                snprintf(msg, sizeof(msg), "%s is empty or too big (max %ld KB)", name, max / 1024);
        if (len > 0) drain_body(s, len, 2L * 1048576);
        send_text_status(s, "413 Payload Too Large", msg);
        return;
    }
    char *body = strstr(buffer, "\r\n\r\n");
    if (!body) {
        send_text_status(s, "400 Bad Request", "Incomplete request");
        return;
    }
    body += 4;
    long have = bytes_received - (long)(body - buffer);
    if (have > len) have = len;

    ensure_dir(OTA_UPLOAD_DIR);
    snprintf(final_name, sizeof(final_name), OTA_UPLOAD_DIR "%s", name);
    snprintf(part, sizeof(part), "%s.part", final_name);
    FILE *fp = fopen(part, "wb");
    if (!fp) {
        send_text_status(s, "500 Internal Server Error", "Cannot write the file on the device");
        return;
    }
    long got = 0;
    int ok = 1;
    if (have > 0) {
        if (fwrite(body, 1, (size_t)have, fp) != (size_t)have) ok = 0;
        got = have;
    }
    char chunk[16384];
    while (ok && got < len) {
        long want = len - got;
        if (want > (long)sizeof(chunk)) want = (long)sizeof(chunk);
        int r = recv(s, chunk, (int)want, 0);
        if (r <= 0) break;                                    /* closed or 10 s silence */
        if (fwrite(chunk, 1, (size_t)r, fp) != (size_t)r) ok = 0;   /* disk full */
        got += r;
    }
    if (fclose(fp) != 0) ok = 0;
    if (!ok || got != len) {
        remove(part);
        snprintf(msg, sizeof(msg), ok ? "Upload of %s incomplete (%ld of %ld bytes)"
                                       : "Cannot save %s on the device (disk full?) (%ld of %ld bytes)", name, got, len);
        write_log(msg);
        send_text_status(s, ok ? "400 Bad Request" : "507 Insufficient Storage", msg);
        return;
    }
    remove(final_name);                     /* rename() does not replace on Windows */
    if (rename(part, final_name) != 0) {
        remove(part);
        send_text_status(s, "500 Internal Server Error", "Cannot save the file on the device");
        return;
    }
    snprintf(msg, sizeof(msg), "Software update: file %s uploaded from the web UI (%ld bytes)", name, len);
    write_log(msg);
    snprintf(msg, sizeof(msg), "OK %ld bytes", len);
    send_text_status(s, "200 OK", msg);
}

void handle_client(socket_t client_sock) {
    char buffer[BUFFER_SIZE];
    int bytes_received = recv_request_head(client_sock, buffer, (int)sizeof(buffer));
    if (bytes_received <= 0) {
        close_socket(client_sock);
        return;
    }
    buffer[bytes_received] = '\0';

    if (strncmp(buffer, "GET ", 4) == 0) {

    if (strncmp(buffer + 4, "/logs", 5) == 0) {
        serve_logs(client_sock);

    } else if (strncmp(buffer + 4, "/get_version", 12) == 0) {
        size_t vlen;
        char *ver = read_file_to_buffer(CONFIG_DIR "version.txt", &vlen);
        if (!ver) {
            const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nN/A";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            char vheader[256];
            snprintf(vheader, sizeof(vheader),
                     "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n", vlen);
            send(client_sock, vheader, (int)strlen(vheader), 0);
            send(client_sock, ver, (int)vlen, 0);
            free(ver);
        }

    } else if (strncmp(buffer + 4, "/load_gnss_receiver_settings", 28) == 0) {

        size_t len;
        char *data = read_file_to_buffer(CONFIG_DIR "save_gnss_receiver_settings.txt", &len);

        if (!data) {
            const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nNO_DATA";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            char header[256];
            snprintf(header, sizeof(header),
                     "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n",
                     len);

            send(client_sock, header, (int)strlen(header), 0);
            send(client_sock, data, (int)len, 0);
            free(data);
        }

    } else if (strncmp(buffer + 4, "/load_wifi", 10) == 0) {
        /* Report only the saved network name (never the password). */
        char raw[1024] = {0}, enc[256], ssid[256] = {0}, out[320];
        FILE *wf = fopen(CONFIG_DIR "wifi_setting.txt", "r");
        if (wf) {
            size_t n = fread(raw, 1, sizeof(raw) - 1, wf);
            raw[n] = '\0';
            fclose(wf);
            raw_form_value(raw, "wifiSSID", enc, sizeof(enc));
            urldecode(enc, ssid);
            raw_form_value(raw, "wifiPassword", enc, sizeof(enc));
        } else {
            enc[0] = '\0';
        }
        int olen = snprintf(out, sizeof(out), "ssid=%.32s\nhas_password=%d\n", ssid, enc[0] ? 1 : 0);
        if (olen < 0 || olen >= (int)sizeof(out)) olen = (int)strlen(out);
        char header[256];
        snprintf(header, sizeof(header),
                 "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nContent-Length: %d\r\n\r\n", olen);
        send(client_sock, header, (int)strlen(header), 0);
        send(client_sock, out, olen, 0);

    } else if (strncmp(buffer + 4, "/pc_link_status", 15) == 0) {
        /* PC (GNSS_NTRIP) mode: connection status written by the Java program (no secrets in it). */
        size_t len;
        char *data = read_file_to_buffer(CONFIG_DIR "pc_link_status.txt", &len);
        if (!data) {
            const char *resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nContent-Length: 10\r\n\r\nstate=off\n";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            char header[256];
            snprintf(header, sizeof(header),
                     "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nContent-Length: %zu\r\n\r\n", len);
            send(client_sock, header, (int)strlen(header), 0);
            send(client_sock, data, (int)len, 0);
            free(data);
        }

    } else if (strncmp(buffer + 4, "/update_status", 14) == 0) {
        /* OTA status written by the root updater (no secrets in it). */
        size_t len;
        char *data = read_file_to_buffer("/run/gnss-update/status", &len);
        if (!data) {
            const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n\r\n";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            /* a request file not yet picked up -> show it as REQUESTED */
            FILE *rq = fopen(CONFIG_DIR "update_request.txt", "r");
            const char *extra = "";
            if (rq) { fclose(rq); extra = "state=REQUESTED\n"; }
            char header[256];
            snprintf(header, sizeof(header),
                     "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nContent-Length: %zu\r\n\r\n",
                     len + strlen(extra));
            send(client_sock, header, (int)strlen(header), 0);
            if (extra[0]) send(client_sock, extra, (int)strlen(extra), 0);
            send(client_sock, data, (int)len, 0);
            free(data);
        }

    } else if (strncmp(buffer + 4, "/load_hotspot", 13) == 0) {
        /* Report only the hotspot NAME (never the password) from hostapd.conf. */
        char ssid[96] = {0};
        FILE *hf = fopen("/etc/hostapd/hostapd.conf", "r");
        if (hf) {
            char hl[256];
            while (fgets(hl, sizeof(hl), hf)) {
                if (strncmp(hl, "ssid=", 5) == 0) {
                    hl[strcspn(hl, "\r\n")] = '\0';
                    snprintf(ssid, sizeof(ssid), "%s", hl + 5);
                    break;
                }
            }
            fclose(hf);
        }
        if (ssid[0] == '\0') {
            const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nNO_DATA";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            char out[160], hdr[160];
            int n = snprintf(out, sizeof(out), "ssid=%s", ssid);
            snprintf(hdr, sizeof(hdr),
                     "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: %d\r\n\r\n", n);
            send(client_sock, hdr, (int)strlen(hdr), 0);
            send(client_sock, out, n, 0);
        }
    } else if (strncmp(buffer + 4, "/load_ip_setting", 16) == 0) {

        /* ip_setting.txt holds IP:PORT + netmask/gateway/dns; fall back to the
           older single-line ip_port.txt if it does not exist yet. */
        size_t len;
        char *data = read_file_to_buffer(CONFIG_DIR "ip_setting.txt", &len);
        if (!data)
            data = read_file_to_buffer(CONFIG_DIR "ip_port.txt", &len);

        if (!data) {
            const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nNO_DATA";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            char header[256];
            snprintf(header, sizeof(header),
                     "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n",
                     len);
            send(client_sock, header, (int)strlen(header), 0);
            send(client_sock, data, (int)len, 0);
            free(data);
        }

    } else if (strncmp(buffer + 4, "/ui/", 4) == 0) {
        char req_path[256];
        sscanf(buffer + 4, "%255[^ ]", req_path);
        if (strstr(req_path, "..")) {
            const char *resp = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nForbidden";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            char filepath[512];
            snprintf(filepath, sizeof(filepath), "%s%s", WEB_DIR, req_path + 1);
            const char *mime = "application/octet-stream";
            if (strstr(req_path, ".css")) mime = "text/css; charset=utf-8";
            else if (strstr(req_path, ".js")) mime = "application/javascript; charset=utf-8";
            size_t flen;
            char *fdata = read_file_to_buffer(filepath, &flen);
            if (!fdata) {
                const char *resp404 = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\n\r\nFile not found";
                send(client_sock, resp404, (int)strlen(resp404), 0);
            } else {
                char fheader[256];
                snprintf(fheader, sizeof(fheader),
                         "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %zu\r\n\r\n",
                         mime, flen);
                send(client_sock, fheader, (int)strlen(fheader), 0);
                send(client_sock, fdata, (int)flen, 0);
                free(fdata);
            }
        }
    } else if (strncmp(buffer + 4, "/list_data", 10) == 0) {
        serve_data_list(client_sock);
    } else if (strncmp(buffer + 4, "/download?", 10) == 0) {
        serve_data_download(client_sock, buffer + 14);   /* text after "GET /download?" */
    } else if (strncmp(buffer + 4, "/list?type=", 11) == 0) {
    char type[32];
    sscanf(buffer + 15, "%31[^ ]", type);
    list_log_files(client_sock, type);
}
else if (strncmp(buffer + 4, "/view?file=", 11) == 0) {
    char file[128];
    sscanf(buffer + 15, "%127[^ ]", file);
    if (strstr(file, "..") || strchr(file, '/') || strchr(file, '\\')) {
        const char *resp = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nForbidden";
        send(client_sock, resp, (int)strlen(resp), 0);
    } else {
        view_log_file(client_sock, file);
    }
}
// ---- Admin routes (Basic Auth protected) ----
else if (strncmp(buffer + 4, "/admin", 6) == 0) {
    if (!check_basic_auth(buffer)) {
        send_auth_required(client_sock);
    } else {
        serve_admin_page(client_sock);
    }
}
else if (strncmp(buffer + 4, "/load_serial", 12) == 0) {
    // Read-only: no auth needed (customer can see serial, but cannot change it)
    serve_serial(client_sock);
}
else {
        serve_index(client_sock);
    }
}    else if (strncmp(buffer, "POST ", 5) == 0) {
        char path[256];
        sscanf(buffer + 5, "%255s", path);

        if (strncmp(path, "/upload_update?", 15) == 0) {     /* streamed, not limited to 4 KB */
            handle_upload(client_sock, path, buffer, bytes_received);
            close_socket(client_sock);
            return;
        }

        // Check auth for admin-only POST endpoints
        if (strcmp(path, "/save_serial") == 0) {
            if (!check_basic_auth(buffer)) {
                send_auth_required(client_sock);
                close_socket(client_sock);
                return;
            }
        }

        int content_length = 0;
        const char *cl_header = find_header(buffer, "Content-Length");
        if (cl_header) {
            content_length = atoi(cl_header);
            if (content_length < 0) content_length = 0;
        }

        char *body_start = strstr(buffer, "\r\n\r\n");
        if (!body_start) {
            /* headers incomplete (too big, or the client stopped sending) - answer
               instead of leaving the browser waiting for nothing */
            printf("POST %s: incomplete request headers.\n", path);
            const char *resp = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\nIncomplete request";
            send(client_sock, resp, (int)strlen(resp), 0);
        } else {
            body_start += 4;
            int header_len = (int)(body_start - buffer);
            int body_bytes = bytes_received - header_len;

            char body[BUFFER_SIZE];
            memset(body, 0, sizeof(body));
            if (body_bytes > 0)
                memcpy(body, body_start, (size_t)body_bytes);

            while (body_bytes < content_length) {
                int r = recv(client_sock, body + body_bytes, sizeof(body) - body_bytes - 1, 0);
                if (r <= 0) break;
                body_bytes += r;
            }
            if (content_length < (int)sizeof(body))
                body[content_length] = '\0';
            else
                body[sizeof(body)-1] = '\0';

            handle_post(client_sock, path, body);
        }
    }
    else {
        const char *resp =
            "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n\r\nUnsupported method";
        send(client_sock, resp, (int)strlen(resp), 0);
    }

    close_socket(client_sock);
}

// Thread wrapper: receives pointer to socket_t (allocated on heap)
THREAD_RETURN client_thread_func(THREAD_PARAM arg) {
    socket_t client = *((socket_t *)arg);
    free(arg); // free the pointer passed from accept loop
    handle_client(client);
#ifdef _WIN32
    return 0;
#else
    return NULL;
#endif
}

int main() {
#ifdef _WIN32
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2,2), &wsa) != 0) {
        fprintf(stderr, "WSAStartup failed\n");
        return 1;
    }
#else
    // Ignore SIGPIPE to prevent termination when sending to closed sockets
    signal(SIGPIPE, SIG_IGN);
#endif

    // Ensure required directories
    ensure_dir(WEB_DIR);
    ensure_dir(UI_DIR);
    ensure_dir(CONFIG_DIR);
    ensure_dir(LOG_DIR);
    printf("Directories ready.\n");

     

    socket_t server_fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (
#ifdef _WIN32
        server_fd == INVALID_SOCKET
#else
        server_fd < 0
#endif
    ) {
        perror("Socket creation failed");
#ifdef _WIN32
        WSACleanup();
#endif
        return 1;
    }

    // Allow address reuse
    int opt = 1;
#ifdef _WIN32
    setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, (const char*)&opt, sizeof(opt));
#else
    setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
#endif

    struct sockaddr_in server_addr;
    memset(&server_addr, 0, sizeof(server_addr));
    server_addr.sin_family = AF_INET;
    server_addr.sin_port = htons(PORT);
    server_addr.sin_addr.s_addr = INADDR_ANY;

    if (bind(server_fd, (struct sockaddr*)&server_addr, sizeof(server_addr)) < 0) {
        perror("Bind failed");
        close_socket(server_fd);
#ifdef _WIN32
        WSACleanup();
#endif
        return 1;
    }

    if (listen(server_fd, BACKLOG) < 0) {
        perror("Listen failed");
        close_socket(server_fd);
#ifdef _WIN32
        WSACleanup();
#endif
        return 1;
    }

    printf("Server running on http://localhost:%d\n", PORT);

    while (1) {
        struct sockaddr_in client_addr;
        socklen_t addr_size = sizeof(client_addr);
        socket_t client = accept(server_fd, (struct sockaddr*)&client_addr, &addr_size);
        if (
#ifdef _WIN32
            client == INVALID_SOCKET
#else
            client < 0
#endif
        ) {
            perror("Accept failed");
            // Defensive: if accept fails (e.g. EMFILE "too many open files"),
            // pause briefly instead of spinning at 100% CPU, then retry.
#ifdef _WIN32
            Sleep(100);
#else
            usleep(100000); // 0.1s
#endif
            continue;
        }

        // Give every client socket a recv/send timeout so a stalled or half-open
        // connection cannot block its worker thread forever (which would leak the
        // file descriptor). After the timeout, recv()/send() return an error, the
        // thread finishes, and close_socket() frees the fd.
        {
#ifdef _WIN32
            DWORD tmo = 10000; // milliseconds
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, (const char*)&tmo, sizeof(tmo));
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, (const char*)&tmo, sizeof(tmo));
#else
            struct timeval tmo;
            tmo.tv_sec = 10;
            tmo.tv_usec = 0;
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tmo, sizeof(tmo));
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tmo, sizeof(tmo));
#endif
        }

        // Allocate socket for thread argument (so each thread gets its own value)
        socket_t *pclient = malloc(sizeof(socket_t));
        if (!pclient) {
            close_socket(client);
            continue;
        }
        *pclient = client;

#ifdef _WIN32
        /* Create a detached thread on Windows */
        uintptr_t thr = _beginthreadex(NULL, 0, client_thread_func, (void*)pclient, 0, NULL);
        if (thr == 0) {
            // thread creation failed
            free(pclient);
            close_socket(client);
            fprintf(stderr, "Failed to create thread\n");
        } else {
            CloseHandle((HANDLE)thr); // detach (close handle, thread keeps running)
        }
#else
        pthread_t tid;
        if (pthread_create(&tid, NULL, client_thread_func, (void*)pclient) != 0) {
            free(pclient);
            close_socket(client);
            fprintf(stderr, "Failed to create pthread\n");
        } else {
            pthread_detach(tid); // let thread resources be reclaimed automatically
        }
#endif
    }

    // unreachable in normal run
    close_socket(server_fd);
#ifdef _WIN32
    WSACleanup();
#endif
    return 0;
}
