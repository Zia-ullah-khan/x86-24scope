bits 64
default rel

%ifndef LINUX
  %ifndef MACOS
    %define WINDOWS 1
  %endif
%endif

%ifdef WINDOWS
extern WSAStartup
extern WSACleanup
extern socket
extern bind
extern listen
extern accept
extern recv
extern send
extern closesocket
extern setsockopt
extern ExitProcess
extern MessageBoxA
extern InternetOpenA
extern InternetOpenUrlA
extern InternetCloseHandle
extern InternetSetOptionA
extern HttpQueryInfoA
extern GetTickCount64

%elifdef MACOS
extern _socket
extern _bind
extern _listen
extern _accept
extern _recv
extern _send
extern _close
extern _setsockopt
extern _signal
extern _exit
extern _write
extern _curl_easy_init
extern _curl_easy_setopt
extern _curl_easy_perform
extern _curl_easy_cleanup
extern _perror
extern _time

%define socket _socket
%define bind _bind
%define listen _listen
%define accept _accept
%define recv _recv
%define send _send
%define close _close
%define setsockopt _setsockopt
%define signal _signal
%define exit _exit
%define write _write
%define curl_easy_init _curl_easy_init
%define curl_easy_setopt _curl_easy_setopt
%define curl_easy_perform _curl_easy_perform
%define curl_easy_cleanup _curl_easy_cleanup
%define perror _perror
%define time _time
%define main _main

%elifdef LINUX
extern socket
extern bind
extern listen
extern accept
extern recv
extern send
extern close
extern setsockopt
extern signal
extern exit
extern write
extern curl_easy_init
extern curl_easy_setopt
extern curl_easy_perform
extern curl_easy_cleanup
extern perror
extern time
%endif

; Socket option numbers differ between platforms
%ifdef LINUX
SOL_SOCKET   equ 1
SO_REUSEADDR equ 2
SO_RCVTIMEO  equ 20
%else
SOL_SOCKET   equ 0xFFFF
SO_REUSEADDR equ 4
SO_RCVTIMEO  equ 0x1006
%endif
SIGPIPE      equ 13

; The upstream is checked at most once per CACHE_SECONDS, however many
; visitors there are, and each check gives up after CHECK_TIMEOUT_MS.
CACHE_SECONDS    equ 30
CHECK_TIMEOUT_MS equ 5000

; WinInet
INTERNET_OPEN_TYPE_PRECONFIG    equ 0
INTERNET_OPTION_CONNECT_TIMEOUT equ 2
INTERNET_OPTION_SEND_TIMEOUT    equ 5
INTERNET_OPTION_RECEIVE_TIMEOUT equ 6
INTERNET_FLAG_RELOAD            equ 0x80000000  ; always ask the server
INTERNET_FLAG_NO_CACHE_WRITE    equ 0x04000000
INTERNET_FLAG_SECURE            equ 0x00800000
INTERNET_FLAG_NO_UI             equ 0x00000200
HTTP_QUERY_STATUS_CODE          equ 19
HTTP_QUERY_FLAG_NUMBER          equ 0x20000000

; libcurl options
CURLOPT_URL            equ 10002
CURLOPT_USERAGENT      equ 10018
CURLOPT_WRITEFUNCTION  equ 20011
CURLOPT_FAILONERROR    equ 45
CURLOPT_TIMEOUT        equ 13
CURLOPT_CONNECTTIMEOUT equ 78
CURLOPT_NOSIGNAL       equ 99

section .data
%ifdef WINDOWS
    wsa_version dw 2, 2
    recv_timeout dd 2000                ; milliseconds
    check_timeout dd CHECK_TIMEOUT_MS
%else
    recv_timeout dq 2, 0                ; seconds, microseconds
    opt_on dd 1
%endif
    sockaddr:
%ifdef MACOS
        sin_len db 16
        sin_family db 2
%else
        sin_family dw 2
%endif
        sin_port dw 0x901F
        sin_addr dd 0
        sin_zero times 8 db 0

    msg_socket_err db "socket failed", 0
    msg_bind_err db "bind failed", 0
    msg_listen_err db "listen failed", 0

    user_agent db "x86-24scope/1.0", 0
    status_url db "https://24data.ptfs.app/controllers", 0

    http_header db "HTTP/1.1 200 OK", 13, 10
                db "Content-Type: text/html; charset=utf-8", 13, 10
                db "Content-Length: "
    header_len equ $ - http_header

    http_footer db 13, 10
                db "Connection: close", 13, 10
                db 13, 10
    footer_len equ $ - http_footer

    online_page db "<!DOCTYPE html>", 13, 10
                db "<html>", 13, 10
                db "<head>", 13, 10
                db '<meta charset="utf-8">', 13, 10
                db '<meta name="viewport" content="width=device-width, initial-scale=1.0">', 13, 10
                db "<title>24data Status</title>", 13, 10
                db "<style>", 13, 10
                db "  :root { color-scheme: dark; --bg: #06111b; --panel: rgba(10, 20, 32, 0.9); --text: #e8f4ff; --muted: #8aa0b8; --accent: #29d38f; }", 13, 10
                db "  * { box-sizing: border-box; }", 13, 10
                db "  body { margin: 0; min-height: 100vh; display: grid; place-items: center; font-family: Arial, Helvetica, sans-serif; color: var(--text); background: radial-gradient(circle at top, rgba(41, 211, 143, 0.14), transparent 32%), linear-gradient(135deg, #050b12 0%, #081521 55%, #0d1f2f 100%); padding: 32px; }", 13, 10
                db "  .card { width: min(720px, 100%); padding: 40px; border: 1px solid rgba(137, 180, 220, 0.18); border-radius: 24px; background: var(--panel); box-shadow: 0 24px 80px rgba(0, 0, 0, 0.4); }", 13, 10
                db "  .eyebrow { margin: 0 0 14px; color: #7fd6ff; text-transform: uppercase; letter-spacing: 0.2em; font-size: 0.78rem; font-weight: 700; }", 13, 10
                db "  h1 { margin: 0; font-size: clamp(2.5rem, 7vw, 5rem); line-height: 0.95; letter-spacing: -0.05em; }", 13, 10
                db "  .online { color: var(--accent); }", 13, 10
                db "  p { margin: 18px 0 0; max-width: 58ch; color: var(--muted); font-size: 1.05rem; line-height: 1.7; }", 13, 10
                db "</style>", 13, 10
                db "</head>", 13, 10
                db "<body>", 13, 10
                db '<main class="card">', 13, 10
                db '<p class="eyebrow">24data listener</p>', 13, 10
                db '<h1>24data is <span class="online">online</span>.</h1>', 13, 10
                db "<p>The server reached https://24data.ptfs.app/controllers and got a response, so the upstream is up.</p>", 13, 10
                db "</main>", 13, 10
                db "</body>", 13, 10
                db "</html>"
    online_len equ $ - online_page

    offline_page db "<!DOCTYPE html>", 13, 10
                 db "<html>", 13, 10
                 db "<head>", 13, 10
                 db '<meta charset="utf-8">', 13, 10
                 db '<meta name="viewport" content="width=device-width, initial-scale=1.0">', 13, 10
                 db "<title>24data Status</title>", 13, 10
                 db "<style>", 13, 10
                 db "  :root { color-scheme: dark; --bg: #160b0b; --panel: rgba(35, 12, 12, 0.9); --text: #fff1f1; --muted: #d6a6a6; --accent: #ff6b6b; }", 13, 10
                 db "  * { box-sizing: border-box; }", 13, 10
                 db "  body { margin: 0; min-height: 100vh; display: grid; place-items: center; font-family: Arial, Helvetica, sans-serif; color: var(--text); background: radial-gradient(circle at top, rgba(255, 107, 107, 0.14), transparent 32%), linear-gradient(135deg, #110505 0%, #240909 55%, #350f0f 100%); padding: 32px; }", 13, 10
                 db "  .card { width: min(720px, 100%); padding: 40px; border: 1px solid rgba(220, 137, 137, 0.18); border-radius: 24px; background: var(--panel); box-shadow: 0 24px 80px rgba(0, 0, 0, 0.4); }", 13, 10
                 db "  .eyebrow { margin: 0 0 14px; color: #ffb0b0; text-transform: uppercase; letter-spacing: 0.2em; font-size: 0.78rem; font-weight: 700; }", 13, 10
                 db "  h1 { margin: 0; font-size: clamp(2.5rem, 7vw, 5rem); line-height: 0.95; letter-spacing: -0.05em; }", 13, 10
                 db "  .offline { color: var(--accent); }", 13, 10
                 db "  p { margin: 18px 0 0; max-width: 58ch; color: var(--muted); font-size: 1.05rem; line-height: 1.7; }", 13, 10
                 db "</style>", 13, 10
                 db "</head>", 13, 10
                 db "<body>", 13, 10
                 db '<main class="card">', 13, 10
                 db '<p class="eyebrow">24data listener</p>', 13, 10
                 db '<h1>24data is <span class="offline">offline</span>.</h1>', 13, 10
                 db "<p>The server could not reach https://24data.ptfs.app/controllers right now.</p>", 13, 10
                 db "</main>", 13, 10
                 db "</body>", 13, 10
                 db "</html>"
    offline_len equ $ - offline_page

    error_title db "Error", 0
    error_msg db "An error occurred.", 0

section .bss
%ifdef WINDOWS
    wsa_data resb 400
%endif
    listen_socket resq 1
    page_content resq 1
    page_length resq 1
    response_buffer resb 4096
    client_socket resq 1
    request_buffer resb 1024
    cached_online resd 1
    cache_valid resd 1
    cache_time resq 1                   ; seconds, from os_now
%ifdef WINDOWS
    internet_session resq 1
    internet_handle resq 1
    http_status resd 1
    http_status_len resd 1
%endif

section .text
%ifdef WINDOWS
global _start
_start:
%else
global main
main:
%endif
    sub rsp, 40
    call os_init
    test eax, eax
    jnz error

    mov rcx, 2
    mov rdx, 1
    xor r8, r8
    call os_socket
    mov [listen_socket], rax
    cmp rax, -1
    je socket_failed_err

    mov rcx, [listen_socket]
    lea rdx, [sockaddr]
    mov r8, 16
    call os_bind
    test eax, eax
    js bind_failed_err

    mov rcx, [listen_socket]
    mov rdx, 5
    call os_listen
    test eax, eax
    js listen_failed_err
    jmp server_loop

socket_failed_err:
    lea rcx, [msg_socket_err]
    call os_perror
    jmp cleanup_WSA

bind_failed_err:
    lea rcx, [msg_bind_err]
    call os_perror
    jmp close_listen

listen_failed_err:
    lea rcx, [msg_listen_err]
    call os_perror
    jmp close_listen

server_loop:
    mov rcx, [listen_socket]
    xor rdx, rdx
    xor r8, r8
    call os_accept
    cmp rax, -1
    je server_loop
    mov [client_socket], rax

    mov rcx, [client_socket]
    lea rdx, [request_buffer]
    mov r8, 1024
    xor r9, r9
    call os_recv
    test eax, eax
    jle close_client                    ; closed, failed or timed out

    call status_cached
    test eax, eax
    jz use_offline_page
    lea rax, [online_page]
    mov [page_content], rax
    mov qword [page_length], online_len
    jmp build_response

use_offline_page:
    lea rax, [offline_page]
    mov [page_content], rax
    mov qword [page_length], offline_len

build_response:
    lea rdi, [response_buffer]

    lea rsi, [http_header]
    mov rcx, header_len
    rep movsb

    mov rax, [page_length]
    mov rcx, 10
    mov rbx, rsp
.convert_length:
    xor rdx, rdx
    div rcx
    push rdx
    test rax, rax
    jnz .convert_length

.write_digits:
    pop rax
    add al, '0'
    stosb
    cmp rsp, rbx
    jne .write_digits

    lea rsi, [http_footer]
    mov rcx, footer_len
    rep movsb

    mov rsi, [page_content]
    mov rcx, [page_length]
    rep movsb

    mov rcx, [client_socket]
    lea rdx, [response_buffer]
    mov r8, rdi
    sub r8, rdx
    xor r9, r9
    call os_send

close_client:
    mov rcx, [client_socket]
    call os_close_socket
    jmp server_loop

; EAX = 1 if 24data is online. Asks the upstream at most once per
; CACHE_SECONDS; in between, every visitor gets the last answer.
status_cached:
    push rbx
    sub rsp, 32
    call os_now
    mov rbx, rax
    cmp dword [cache_valid], 0
    je .refresh
    sub rax, [cache_time]
    cmp rax, CACHE_SECONDS
    jb .cached
.refresh:
    call check_24data_online
    mov [cached_online], eax
    mov [cache_time], rbx
    mov dword [cache_valid], 1
.cached:
    mov eax, [cached_online]
    add rsp, 32
    pop rbx
    ret

; EAX = 1 if the controllers endpoint answers with a 2xx or 3xx status
check_24data_online:
%ifdef WINDOWS
    push rbx
    sub rsp, 48

    lea rcx, [user_agent]
    mov edx, INTERNET_OPEN_TYPE_PRECONFIG
    xor r8, r8
    xor r9, r9
    mov qword [rsp + 32], 0
    call InternetOpenA
    test rax, rax
    jz .offline
    mov [internet_session], rax

    ; Without these, WinInet waits tens of seconds on a dead upstream
    mov ebx, INTERNET_OPTION_CONNECT_TIMEOUT
    call .set_timeout
    mov ebx, INTERNET_OPTION_SEND_TIMEOUT
    call .set_timeout
    mov ebx, INTERNET_OPTION_RECEIVE_TIMEOUT
    call .set_timeout

    mov rcx, [internet_session]
    lea rdx, [status_url]
    xor r8, r8
    xor r9, r9
    mov eax, INTERNET_FLAG_RELOAD | INTERNET_FLAG_NO_CACHE_WRITE | INTERNET_FLAG_SECURE | INTERNET_FLAG_NO_UI
    mov qword [rsp + 32], rax
    mov qword [rsp + 40], 0
    call InternetOpenUrlA
    test rax, rax
    jz .close_session_offline
    mov [internet_handle], rax

    ; A response alone is not enough: a 5xx means the service is down
    mov dword [http_status], 0
    mov dword [http_status_len], 4
    mov rcx, [internet_handle]
    mov edx, HTTP_QUERY_STATUS_CODE | HTTP_QUERY_FLAG_NUMBER
    lea r8, [http_status]
    lea r9, [http_status_len]
    mov qword [rsp + 32], 0
    call HttpQueryInfoA
    xor ebx, ebx
    test eax, eax
    jz .close_handle
    mov eax, [http_status]
    cmp eax, 200
    jb .close_handle
    cmp eax, 400
    jae .close_handle
    mov ebx, 1

.close_handle:
    mov rcx, [internet_handle]
    call InternetCloseHandle
    mov rcx, [internet_session]
    call InternetCloseHandle
    mov eax, ebx
    add rsp, 48
    pop rbx
    ret

.close_session_offline:
    mov rcx, [internet_session]
    call InternetCloseHandle
.offline:
    xor eax, eax
    add rsp, 48
    pop rbx
    ret

; EBX = option number
.set_timeout:
    sub rsp, 40
    mov rcx, [internet_session]
    mov edx, ebx
    lea r8, [check_timeout]
    mov r9d, 4
    call InternetSetOptionA
    add rsp, 40
    ret
%else ; LINUX or MACOS
    push rbp
    mov rbp, rsp
    push rbx
    push r12

    call curl_easy_init
    test rax, rax
    jz .offline
    mov rbx, rax

    mov rdi, rbx
    mov esi, CURLOPT_URL
    lea rdx, [status_url]
    xor eax, eax
    call curl_easy_setopt

    mov rdi, rbx
    mov esi, CURLOPT_USERAGENT
    lea rdx, [user_agent]
    xor eax, eax
    call curl_easy_setopt

    ; A plain GET (some servers refuse HEAD); the body is thrown away
    mov rdi, rbx
    mov esi, CURLOPT_WRITEFUNCTION
    lea rdx, [discard_body]
    xor eax, eax
    call curl_easy_setopt

    ; HTTP 400 and up counts as a failure, not as "online"
    mov rdi, rbx
    mov esi, CURLOPT_FAILONERROR
    mov edx, 1
    xor eax, eax
    call curl_easy_setopt

    mov rdi, rbx
    mov esi, CURLOPT_TIMEOUT
    mov edx, CHECK_TIMEOUT_MS / 1000
    xor eax, eax
    call curl_easy_setopt

    mov rdi, rbx
    mov esi, CURLOPT_CONNECTTIMEOUT
    mov edx, 3
    xor eax, eax
    call curl_easy_setopt

    ; No signals for timeouts: safe without a signal handler
    mov rdi, rbx
    mov esi, CURLOPT_NOSIGNAL
    mov edx, 1
    xor eax, eax
    call curl_easy_setopt

    mov rdi, rbx
    call curl_easy_perform
    mov r12, rax

    mov rdi, rbx
    call curl_easy_cleanup

    test r12, r12
    jnz .offline

    mov eax, 1
    jmp .done
.offline:
    xor eax, eax
.done:
    pop r12
    pop rbx
    pop rbp
    ret

; size_t discard_body(char *data, size_t size, size_t nmemb, void *user)
discard_body:
    mov rax, rsi
    imul rax, rdx
    ret
%endif

close_listen:
    mov rcx, [listen_socket]
    call os_close_socket

cleanup_WSA:
    call os_cleanup

error:
    call os_error
    mov rcx, 1
    call os_exit

%ifdef WINDOWS

os_init:
    sub rsp, 40
    mov rcx, [wsa_version]
    lea rdx, [wsa_data]
    call WSAStartup
    add rsp, 40
    ret

os_cleanup:
    sub rsp, 40
    call WSACleanup
    add rsp, 40
    ret

os_socket:
    sub rsp, 40
    call socket
    add rsp, 40
    ret

os_bind:
    sub rsp, 40
    call bind
    add rsp, 40
    ret

os_listen:
    sub rsp, 40
    call listen
    add rsp, 40
    ret

; Browsers open spare connections and leave them silent; the timeout keeps
; one from blocking everybody else
os_accept:
    push rbx
    sub rsp, 48
    call accept
    mov rbx, rax
    cmp rax, -1
    je .done
    mov rcx, rbx
    mov edx, SOL_SOCKET
    mov r8d, SO_RCVTIMEO
    lea r9, [recv_timeout]
    mov qword [rsp + 32], 4
    call setsockopt
.done:
    mov rax, rbx
    add rsp, 48
    pop rbx
    ret

os_recv:
    sub rsp, 40
    call recv
    add rsp, 40
    ret

os_send:
    sub rsp, 40
    call send
    add rsp, 40
    ret

os_close_socket:
    sub rsp, 40
    call closesocket
    add rsp, 40
    ret

os_exit:
    sub rsp, 40
    call ExitProcess
    add rsp, 40
    ret

os_error:
    sub rsp, 40
    xor rcx, rcx
    lea rdx, [error_msg]
    lea r8, [error_title]
    xor r9, r9
    call MessageBoxA
    add rsp, 40
    ret

os_perror:
    ret

; RAX = seconds since boot
os_now:
    sub rsp, 40
    call GetTickCount64
    xor edx, edx
    mov ecx, 1000
    div rcx
    add rsp, 40
    ret

%else ; LINUX or MACOS

os_init:
    ; A client that disconnects mid-download must not kill the server
    sub rsp, 8
    mov edi, SIGPIPE
    mov esi, 1                          ; SIG_IGN
    call signal
    add rsp, 8
    xor eax, eax
    ret

os_cleanup:
    ret

os_socket:
    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    push rbx
    call socket
    movsxd rbx, eax                     ; int result: -1 must stay -1
    ; Allow restarting while old connections are still in TIME_WAIT
    mov edi, ebx
    mov esi, SOL_SOCKET
    mov edx, SO_REUSEADDR
    lea rcx, [opt_on]
    mov r8d, 4
    call setsockopt
    mov rax, rbx
    pop rbx
    ret

os_bind:
    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    jmp bind

os_listen:
    mov rdi, rcx
    mov rsi, rdx
    jmp listen

; Browsers open spare connections and leave them silent; the timeout keeps
; one from blocking everybody else
os_accept:
    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    push rbx
    call accept
    movsxd rbx, eax
    mov edi, ebx
    mov esi, SOL_SOCKET
    mov edx, SO_RCVTIMEO
    lea rcx, [recv_timeout]
    mov r8d, 16
    call setsockopt
    mov rax, rbx
    pop rbx
    ret

os_recv:
    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    mov rcx, r9
    jmp recv

os_send:
    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    mov rcx, r9
    jmp send

os_close_socket:
    mov rdi, rcx
    jmp close

os_exit:
    mov rdi, rcx
    jmp exit

os_error:
    mov rdi, 2
    lea rsi, [error_msg]
    mov rdx, 18
    sub rsp, 8
    call write
    add rsp, 8
    ret

os_perror:
    mov rdi, rcx
    sub rsp, 8
    call perror
    add rsp, 8
    ret

; RAX = seconds since the epoch
os_now:
    sub rsp, 8
    xor edi, edi
    call time
    add rsp, 8
    ret

%endif