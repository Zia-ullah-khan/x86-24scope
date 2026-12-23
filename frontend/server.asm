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
extern CreateFileA
extern ReadFile
extern CloseHandle
extern GetFileSize
extern CreateThread
extern GetProcessHeap
extern HeapAlloc
extern HeapFree

extern index_html
extern radar_html

GENERIC_READ equ 0x80000000
FILE_SHARE_READ equ 1
OPEN_EXISTING equ 3
FILE_ATTRIBUTE_NORMAL equ 0x80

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
extern _open
extern _read
extern _lseek
extern _exit
extern _write
extern _malloc
extern _free
extern _pthread_create
extern _pthread_detach

extern _index_html
extern _radar_html

%define socket _socket
%define bind _bind
%define listen _listen
%define accept _accept
%define recv _recv
%define send _send
%define close _close
%define setsockopt _setsockopt
%define signal _signal
%define open _open
%define read _read
%define lseek _lseek
%define exit _exit
%define write _write
%define malloc _malloc
%define free _free
%define pthread_create _pthread_create
%define pthread_detach _pthread_detach
%define index_html _index_html
%define radar_html _radar_html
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
extern open
extern read
extern lseek
extern exit
extern write
extern malloc
extern free
extern pthread_create
extern pthread_detach

extern index_html
extern radar_html
%endif

; Socket option numbers differ between platforms
%ifdef LINUX
SOL_SOCKET   equ 1
SO_REUSEADDR equ 2
SO_RCVTIMEO  equ 20
SO_SNDTIMEO  equ 21
%else
SOL_SOCKET   equ 0xFFFF
SO_REUSEADDR equ 4
SO_RCVTIMEO  equ 0x1006
SO_SNDTIMEO  equ 0x1005
%endif
SIGPIPE      equ 13

; Each connection runs on its own thread, so a slow or stalled client only
; ties up its own thread. The cap stops a flood of connections from
; exhausting threads and memory; extra clients get a quick 503.
MAX_CONNS    equ 64
LISTEN_BACKLOG equ 64

; Per-connection state, allocated on the heap by the connection's thread and
; addressed through r15 (callee-saved on both Win64 and System V).
struc ctx
    .sock    resq 1
    .file    resq 1
    .fsize   resd 1
    .bread   resd 1
    .ctype   resq 1
    .page    resq 1
    .pagelen resq 1
    .head    resq 1                     ; nonzero for HEAD: send headers only
    .digits  resb 32
    .hdr     resb 512
    .req     resb 2048
    .path    resb 1024
    .fpath   resb 2048
    .chunk   resb 32768
endstruc

section .data
%ifdef WINDOWS
    wsa_version dw 2, 2
    recv_timeout dd 5000                ; milliseconds
    send_timeout dd 15000               ; milliseconds
%else
    recv_timeout dq 5, 0                ; seconds, microseconds
    send_timeout dq 15, 0               ; seconds, microseconds
    opt_on dd 1
%endif
    active_conns dd 0
    sockaddr:
%ifdef MACOS
        sin_len db 16
        sin_family db 2
%else
        sin_family dw 2
%endif
        sin_port dw 0x9B1F
%ifdef LOCALHOST_ONLY
        sin_addr dd 0x0100007F          ; 127.0.0.1: only reachable via a local reverse proxy
%else
        sin_addr dd 0                   ; all interfaces
%endif
        sin_zero times 8 db 0

    http_header db "HTTP/1.1 200 OK", 13, 10
                db "Content-Type: text/html; charset=utf-8", 13, 10
                db "Content-Length: "
    header_len equ $ - http_header

    http_ok_type db "HTTP/1.1 200 OK", 13, 10
                 db "Content-Type: "
    http_ok_type_len equ $ - http_ok_type

    http_len_tag db 13, 10, "Content-Length: "
    http_len_tag_len equ $ - http_len_tag

    http_footer db 13, 10
                db "Connection: close", 13, 10
                db 13, 10
    footer_len equ $ - http_footer

    http_404 db "HTTP/1.1 404 Not Found", 13, 10
             db "Content-Type: text/plain", 13, 10
             db "Content-Length: 9", 13, 10
             db "Connection: close", 13, 10, 13, 10
             db "Not Found"
    http_404_len equ $ - http_404

    http_400 db "HTTP/1.1 400 Bad Request", 13, 10
             db "Content-Type: text/plain", 13, 10
             db "Content-Length: 11", 13, 10
             db "Connection: close", 13, 10, 13, 10
             db "Bad Request"
    http_400_len equ $ - http_400

    http_503 db "HTTP/1.1 503 Service Unavailable", 13, 10
             db "Content-Type: text/plain", 13, 10
             db "Content-Length: 4", 13, 10
             db "Retry-After: 2", 13, 10
             db "Connection: close", 13, 10, 13, 10
             db "Busy"
    http_503_len equ $ - http_503

    ctype_svg db "image/svg+xml", 0
    ctype_png db "image/png", 0
    ctype_jpg db "image/jpeg", 0

%ifdef WINDOWS
    static_prefix db "frontend\static", 0
%else
    static_prefix db "frontend/static", 0
%endif
    error_title db "Error", 0
    error_msg db "An error occurred.", 0

section .bss
%ifdef WINDOWS
    wsa_data resb 400
%endif
    listen_socket resq 1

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
    je cleanup_WSA

    mov rcx, [listen_socket]
    lea rdx, [sockaddr]
    mov r8, 16
    call os_bind
    test eax, eax
    js close_listen

    mov rcx, [listen_socket]
    mov rdx, LISTEN_BACKLOG
    call os_listen
    test eax, eax
    js close_listen

server_loop:
    mov rcx, [listen_socket]
    xor rdx, rdx
    xor r8, r8
    call os_accept
    cmp rax, -1
    je server_loop
    mov rbx, rax                        ; main never returns: rbx is free

    cmp dword [active_conns], MAX_CONNS
    jae .busy
    lock inc dword [active_conns]
    mov rcx, rbx
    call os_spawn                       ; the new thread owns the socket now
    test eax, eax
    jnz server_loop
    lock dec dword [active_conns]

.busy:
    ; The send timeout is already set, so this cannot stall the accept loop
    mov rcx, rbx
    lea rdx, [http_503]
    mov r8, http_503_len
    xor r9, r9
    call os_send
    mov rcx, rbx
    call os_close_socket
    jmp server_loop

; Thread body, shared by all platforms. rcx = client socket.
; Returns 0 (the thread's exit code / NULL).
handle_connection:
    push r15
    push rbx
    sub rsp, 40
    mov rbx, rcx

    mov rcx, ctx_size
    call os_alloc
    test rax, rax
    jz .closed
    mov r15, rax
    mov [r15 + ctx.sock], rbx
    mov qword [r15 + ctx.head], 0

    call serve_request

    mov rcx, r15
    call os_free
.closed:
    mov rcx, rbx
    call os_close_socket
    lock dec dword [active_conns]
    xor eax, eax
    add rsp, 40
    pop rbx
    pop r15
    ret

; r15 = connection context
serve_request:
    push rbx

    mov rcx, [r15 + ctx.sock]
    lea rdx, [r15 + ctx.req]
    mov r8, 2047                        ; leave room for the terminator
    xor r9, r9
    call os_recv
    test eax, eax
    jle .out                            ; closed, failed or timed out
    mov eax, eax
    mov byte [r15 + ctx.req + rax], 0

    lea rdi, [r15 + ctx.req]
    call parse_path
    test eax, eax
    jz .bad

    lea rsi, [r15 + ctx.path]
    call path_is_root
    test eax, eax
    jnz .index

    lea rsi, [r15 + ctx.path]
    call path_is_radar
    test eax, eax
    jnz .radar

    call try_static
    jmp .out

.index:
    call index_html
    jmp .html
.radar:
    call radar_html
.html:
    mov [r15 + ctx.page], rax
    mov [r15 + ctx.pagelen], rdx

    lea rdi, [r15 + ctx.hdr]
    lea rsi, [http_header]
    mov rcx, header_len
    rep movsb
    mov rax, [r15 + ctx.pagelen]
    call write_decimal
    lea rsi, [http_footer]
    mov rcx, footer_len
    rep movsb

    lea rdx, [r15 + ctx.hdr]
    mov r8, rdi
    sub r8, rdx
    call send_all
    test eax, eax
    jz .out
    cmp qword [r15 + ctx.head], 0
    jne .out
    ; The pages are read-only data, so threads can send them directly
    mov rdx, [r15 + ctx.page]
    mov r8, [r15 + ctx.pagelen]
    call send_all
    jmp .out

.bad:
    lea rdx, [http_400]
    mov r8, http_400_len
    call send_all

.out:
    pop rbx
    ret

; Send r8 bytes from rdx on the context's socket, looping over partial
; sends. Returns eax = 1 when everything went, 0 on error or timeout.
send_all:
    push rbx
    push r12
    push r13
    mov r12, rdx
    mov r13, r8
.loop:
    test r13, r13
    jz .ok
    mov rcx, [r15 + ctx.sock]
    mov rdx, r12
    mov r8, r13
    xor r9, r9
    call os_send
    test eax, eax
    jle .fail
    movsxd rax, eax
    add r12, rax
    sub r13, rax
    jmp .loop
.ok:
    mov eax, 1
    jmp .done
.fail:
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    ret

; Append rax as decimal at rdi (advances rdi)
write_decimal:
    push rbx
    push rcx
    push rdx
    push rsi
    lea rsi, [r15 + ctx.digits]
    mov rbx, 10
    xor ecx, ecx
    test rax, rax
    jnz .div
    mov byte [rsi], '0'
    mov ecx, 1
    jmp .emit
.div:
    xor rdx, rdx
    div rbx
    add dl, '0'
    mov [rsi + rcx], dl
    inc ecx
    test rax, rax
    jnz .div
.emit:
    mov ebx, ecx
.out:
    dec ebx
    mov al, [rsi + rbx]
    stosb
    test ebx, ebx
    jnz .out
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; rdi = NUL-terminated request. Decodes the path into ctx.path.
; Returns eax = 1 on success, 0 for a malformed request.
parse_path:
    mov eax, [rdi]
    cmp eax, 0x20544547  ; "GET "
    je .is_get
    cmp eax, 0x44414548  ; "HEAD"
    jne .fail
    cmp byte [rdi + 4], ' '
    jne .fail
    mov qword [r15 + ctx.head], 1
    add rdi, 5
    jmp .parse_body
.is_get:
    add rdi, 4
.parse_body:
    lea rsi, [r15 + ctx.path]
    xor ecx, ecx
.next:
    movzx eax, byte [rdi]
    test al, al
    jz .done
    cmp al, ' '
    je .done
    cmp al, '?'
    je .done
    cmp al, 13
    je .done
    cmp ecx, 1000
    jae .fail
    cmp al, '%'
    jne .plain
    ; Check each digit before reading the next one: if [rdi + 1] is the
    ; terminator it is not a hex digit, so we never read past the request.
    movzx eax, byte [rdi + 1]
    call hex_val
    test eax, eax
    js .fail
    mov edx, eax
    shl edx, 4
    movzx eax, byte [rdi + 2]
    call hex_val
    test eax, eax
    js .fail
    or eax, edx
    jz .fail                            ; %00 would cut the path short
    mov [rsi], al
    inc rsi
    add rdi, 3
    inc ecx
    jmp .next
.plain:
    cmp al, '+'
    jne .store
    mov al, ' '
.store:
    mov [rsi], al
    inc rsi
    inc rdi
    inc ecx
    jmp .next
.done:
    mov byte [rsi], 0
    test ecx, ecx
    jnz .ok
    mov byte [r15 + ctx.path], '/'
    mov byte [r15 + ctx.path + 1], 0
.ok:
    mov eax, 1
    ret
.fail:
    xor eax, eax
    ret

; eax = character. Returns its hex value, or -1 if it is not a hex digit.
hex_val:
    cmp eax, '0'
    jb .no
    cmp eax, '9'
    jbe .d
    cmp eax, 'A'
    jb .no
    cmp eax, 'F'
    jbe .H
    cmp eax, 'a'
    jb .no
    cmp eax, 'f'
    ja .no
    sub eax, 'a' - 10
    ret
.H:
    sub eax, 'A' - 10
    ret
.d:
    sub eax, '0'
    ret
.no:
    mov eax, -1
    ret

path_is_root:
    cmp byte [rsi], '/'
    jne .no
    cmp byte [rsi + 1], 0
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

path_is_radar:
    cmp byte [rsi], '/'
    jne .no
    cmp dword [rsi + 1], 'rada'
    jne .no
    cmp byte [rsi + 5], 'r'
    jne .no
    movzx eax, byte [rsi + 6]
    test al, al
    jz .yes
    cmp al, '/'
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

try_static:
    push rbx
    push rsi
    push rdi

    ; Reject "..", backslashes, drive/stream colons and control characters
    lea rsi, [r15 + ctx.path]
.scan:
    movzx eax, byte [rsi]
    test al, al
    jz .scanned
    cmp al, 0x20
    jb .fail
    cmp al, '\'
    je .fail
    cmp al, ':'
    je .fail
    cmp word [rsi], '..'
    je .fail
    inc rsi
    jmp .scan
.scanned:

    ; Only serve the asset types the site uses. This also keeps out
    ; directories and Windows device names such as /CON.
    call choose_ctype
    test rax, rax
    jz .fail

    lea rsi, [static_prefix]
    lea rdi, [r15 + ctx.fpath]
.cp1:
    lodsb
    test al, al
    jz .cp1done
    stosb
    jmp .cp1
.cp1done:
    lea rsi, [r15 + ctx.path]
.cp2:
    lodsb
    test al, al
    jz .cp2done
%ifdef WINDOWS
    cmp al, '/'
    jne .put
    mov al, '\'
.put:
%endif
    stosb
    jmp .cp2
.cp2done:
    mov byte [rdi], 0

    lea rcx, [r15 + ctx.fpath]
    call os_open_file
    cmp rax, -1
    je .fail

    mov [r15 + ctx.file], rax
    mov rcx, rax
    call os_get_file_size
    cmp eax, -1
    je .fail_close
    mov [r15 + ctx.fsize], eax

    lea rdi, [r15 + ctx.hdr]
    lea rsi, [http_ok_type]
    mov rcx, http_ok_type_len
    rep movsb
    mov rsi, [r15 + ctx.ctype]
.ctype:
    lodsb
    test al, al
    jz .ctype_done
    stosb
    jmp .ctype
.ctype_done:
    lea rsi, [http_len_tag]
    mov rcx, http_len_tag_len
    rep movsb
    mov eax, [r15 + ctx.fsize]
    call write_decimal
    lea rsi, [http_footer]
    mov rcx, footer_len
    rep movsb

    lea rdx, [r15 + ctx.hdr]
    mov r8, rdi
    sub r8, rdx
    call send_all
    test eax, eax
    jz .done
    cmp qword [r15 + ctx.head], 0
    jne .done

.read:
    mov rcx, [r15 + ctx.file]
    lea rdx, [r15 + ctx.chunk]
    mov r8d, 32768
    lea r9, [r15 + ctx.bread]
    call os_read_file
    test eax, eax
    jz .done
    mov r8d, [r15 + ctx.bread]
    test r8d, r8d
    jz .done
    lea rdx, [r15 + ctx.chunk]
    call send_all
    test eax, eax
    jnz .read                           ; stop if the client went away or stalled

.done:
    mov rcx, [r15 + ctx.file]
    call os_close_file
    pop rdi
    pop rsi
    pop rbx
    ret

.fail_close:
    mov rcx, [r15 + ctx.file]
    call os_close_file
.fail:
    lea rdx, [http_404]
    mov r8, http_404_len
    call send_all
    pop rdi
    pop rsi
    pop rbx
    ret

; Sets ctx.ctype from the path's extension and returns it in rax,
; or returns 0 for any other extension.
choose_ctype:
    lea rsi, [r15 + ctx.path]
    xor ecx, ecx
.len:
    cmp byte [rsi + rcx], 0
    je .got
    inc ecx
    jmp .len
.got:
    cmp ecx, 4
    jb .none
    mov eax, [rsi + rcx - 4]
    or eax, 0x20202000                  ; lower-case the letters, keep the dot
    cmp eax, '.svg'
    je .svg
    cmp eax, '.png'
    je .png
    cmp eax, '.jpg'
    je .jpg
.none:
    xor eax, eax
    ret
.svg:
    lea rax, [ctype_svg]
    jmp .set
.png:
    lea rax, [ctype_png]
    jmp .set
.jpg:
    lea rax, [ctype_jpg]
.set:
    mov [r15 + ctx.ctype], rax
    ret

close_listen:
    mov rcx, [listen_socket]
    call os_close_socket

cleanup_WSA:
    call os_cleanup

exit_process:
    xor ecx, ecx
    call os_exit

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

; Timeouts on every client socket: a silent client is dropped after the
; receive timeout, and a client that stops reading after the send timeout.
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
    mov rcx, rbx
    mov edx, SOL_SOCKET
    mov r8d, SO_SNDTIMEO
    lea r9, [send_timeout]
    mov qword [rsp + 32], 4
    call setsockopt
.done:
    mov rax, rbx
    add rsp, 48
    pop rbx
    ret

; rcx = client socket. Starts handle_connection on a new thread.
; Returns eax = 1 on success, 0 if the thread could not be created.
os_spawn:
    sub rsp, 56
    mov r9, rcx                         ; lpParameter = socket
    xor ecx, ecx                        ; default security
    xor edx, edx                        ; default stack size
    lea r8, [handle_connection]
    mov qword [rsp + 32], 0             ; run immediately
    mov qword [rsp + 40], 0             ; thread id not needed
    call CreateThread
    test rax, rax
    jz .fail
    mov rcx, rax                        ; the thread runs on without its handle
    call CloseHandle
    mov eax, 1
    jmp .done
.fail:
    xor eax, eax
.done:
    add rsp, 56
    ret

os_alloc:
    push rbx
    sub rsp, 32
    mov rbx, rcx
    call GetProcessHeap
    mov rcx, rax
    xor edx, edx
    mov r8, rbx
    call HeapAlloc
    add rsp, 32
    pop rbx
    ret

os_free:
    push rbx
    sub rsp, 32
    mov rbx, rcx
    call GetProcessHeap
    mov rcx, rax
    xor edx, edx
    mov r8, rbx
    call HeapFree
    add rsp, 32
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

os_open_file:
    sub rsp, 72                         ; shadow + 3 args, keeps rsp 16-aligned
    mov rdx, GENERIC_READ
    mov r8d, FILE_SHARE_READ
    xor r9, r9
    mov qword [rsp + 32], OPEN_EXISTING
    mov qword [rsp + 40], FILE_ATTRIBUTE_NORMAL
    mov qword [rsp + 48], 0
    call CreateFileA
    add rsp, 72
    ret

os_get_file_size:
    sub rsp, 40
    xor rdx, rdx
    call GetFileSize
    add rsp, 40
    ret

os_read_file:
    sub rsp, 40
    mov qword [rsp + 32], 0
    call ReadFile
    add rsp, 40
    ret

os_close_file:
    sub rsp, 40
    call CloseHandle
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

; Timeouts on every client socket: a silent client is dropped after the
; receive timeout, and a client that stops reading after the send timeout.
os_accept:
    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    push rbx
    call accept
    movsxd rbx, eax
    test ebx, ebx
    js .done
    mov edi, ebx
    mov esi, SOL_SOCKET
    mov edx, SO_RCVTIMEO
    lea rcx, [recv_timeout]
    mov r8d, 16
    call setsockopt
    mov edi, ebx
    mov esi, SOL_SOCKET
    mov edx, SO_SNDTIMEO
    lea rcx, [send_timeout]
    mov r8d, 16
    call setsockopt
.done:
    mov rax, rbx
    pop rbx
    ret

; pthread entry: void *thread_entry(void *socket)
thread_entry:
    mov rcx, rdi
    jmp handle_connection

; rcx = client socket. Starts handle_connection on a detached thread.
; Returns eax = 1 on success, 0 if the thread could not be created.
os_spawn:
    push rbx
    sub rsp, 16                         ; [rsp] = pthread_t
    mov rbx, rcx
    lea rdi, [rsp]
    xor esi, esi
    lea rdx, [thread_entry]
    mov rcx, rbx
    call pthread_create
    test eax, eax
    jnz .fail
    mov rdi, [rsp]
    call pthread_detach
    mov eax, 1
    jmp .done
.fail:
    xor eax, eax
.done:
    add rsp, 16
    pop rbx
    ret

os_alloc:
    mov rdi, rcx
    jmp malloc

os_free:
    mov rdi, rcx
    jmp free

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

os_open_file:
    mov rdi, rcx
    xor esi, esi
    sub rsp, 8
    xor eax, eax
    call open
    movsxd rax, eax
    add rsp, 8
    ret

os_get_file_size:
    push rbx
    push r12
    sub rsp, 8

    mov rbx, rcx ; fd

    mov rdi, rbx
    xor rsi, rsi
    mov rdx, 2   ; SEEK_END = 2
    call lseek
    mov r12, rax ; save size in r12

    mov rdi, rbx
    xor rsi, rsi
    xor rdx, rdx ; SEEK_SET = 0
    call lseek

    mov rax, r12 ; restore size to return in rax

    add rsp, 8
    pop r12
    pop rbx
    ret

os_read_file:
    push rbp
    mov rbp, rsp
    push rbx

    mov rbx, r9

    mov rdi, rcx
    mov rsi, rdx
    mov rdx, r8
    sub rsp, 8
    call read
    add rsp, 8

    test rax, rax
    js .error

    mov [rbx], eax
    mov eax, 1
    jmp .done
.error:
    xor eax, eax
.done:
    pop rbx
    pop rbp
    ret

os_close_file:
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

%endif
