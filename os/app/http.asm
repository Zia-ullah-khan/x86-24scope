; ==============================================================================
; x86-24scope OS - HTTP Server & OS Porting Layer
; ==============================================================================
bits 64
default rel

section .text

global http_server_start

extern index_html
extern radar_html
extern fat32_open
extern fat32_read
extern tcp_listen
extern tcp_accept
extern tcp_send
extern tcp_send_header
extern dhcp_poll
extern tcp_poll
extern tcp_recv
extern tcp_close
extern wifi_recv_packet
extern net_handle_packet
extern network_rx_buffer
extern con_puts
extern con_newline
extern con_heartbeat
extern serial_puts
extern sleep_ms

extern get_ticks

; HTTP constants
FILE_CHUNK       equ 2097152        ; files are sent in pieces of this size
                                    ; (a multiple of every FAT cluster size)
REQUEST_MAX      equ 2047
REQUEST_WAIT_MS  equ 2000
header_len       equ 73
http_ok_type_len equ 31
http_len_tag_len equ 18
footer_len       equ 23

http_server_start:
    push rbp
    mov rbp, rsp
    sub rsp, 40

    lea rcx, [msg_http_start]
    call con_puts
    lea rcx, [msg_http_start]
    call serial_puts

    ; 1. Listen on Port 8091
    mov rcx, 8091
    call tcp_listen
    test rax, rax
    jz .error

.server_loop:
    ; 2. Accept client connection (cooperative poll inside)
    call os_accept
    cmp rax, -1
    je .server_loop
    mov [client_socket], rax

    ; 3. Receive HTTP request
    mov rcx, [client_socket]
    lea rdx, [request_buffer]
    call recv_request
    test rax, rax
    jz .close_client

    ; 4. Parse path
    lea rdi, [request_buffer]
    call parse_path
    test eax, eax
    jz .do_404

    ; 5. Serve routes
    lea rsi, [path_buffer]
    call path_is_root
    test eax, eax
    jnz .serve_index

    lea rsi, [path_buffer]
    call path_is_radar
    test eax, eax
    jnz .serve_radar

    ; Try serving static file
    call try_static
    jmp .close_client

.serve_index:
    call index_html
    jmp .send_html

.serve_radar:
    call radar_html

.send_html:
    mov [page_content], rax
    mov [page_length], rdx

    ; Build response header only (body sent separately)
    lea rdi, [response_buffer]
    lea rsi, [http_header]
    mov rcx, header_len
    rep movsb

    ; Write length tag
    mov rax, [page_length]
    call write_decimal

    ; Write footer
    lea rsi, [http_footer]
    mov rcx, footer_len
    rep movsb

    ; Queue header; it goes out together with the body
    mov rcx, [client_socket]
    lea rdx, [response_buffer]
    mov r8, rdi
    sub r8, rdx
    call tcp_send_header

    ; Send HTML body
    mov rcx, [client_socket]
    mov rdx, [page_content]
    mov r8, [page_length]
    call os_send

    jmp .close_client

.do_404:
    mov rcx, [client_socket]
    lea rdx, [http_404]
    mov r8, http_404_len
    call os_send

.close_client:
    mov rcx, [client_socket]
    call os_close_socket
    jmp .server_loop

.error:
    lea rcx, [msg_http_err]
    call con_puts
    lea rcx, [msg_http_err]
    call serial_puts
    add rsp, 40
    pop rbp
    ret

; Co-operative Accept
os_accept:
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 32

.loop:
    call con_heartbeat              ; Blink liveness indicator
    call dhcp_poll                  ; Keep trying if boot got no lease
    call tcp_poll                   ; Finish closing connections
    xor ebx, ebx                    ; ebx = 1 if a packet was handled

    ; Perform network background poll
    lea rcx, [network_rx_buffer]
    call wifi_recv_packet
    test rax, rax
    jz .no_rx
    lea rcx, [network_rx_buffer]
    mov rdx, rax
    call net_handle_packet
    mov ebx, 1
.no_rx:
    ; Try accepting connection on port 8091
    mov ecx, 8091
    lea rdx, [client_socket_id]
    call tcp_accept
    test rax, rax
    jnz .found

    ; Sleep 1ms to prevent high CPU pinning, but not while packets are queued
    test ebx, ebx
    jnz .loop
    mov rcx, 1
    call sleep_ms
    jmp .loop

.found:
    mov eax, [client_socket_id]
    add rsp, 32
    pop rbx
    pop rbp
    ret

; Receive a request up to the blank line that ends its headers; it may arrive
; in several packets. Gives up waiting after REQUEST_WAIT_MS.
; RCX = Socket ID, RDX = Buffer (REQUEST_MAX + 1 bytes)
; RAX = length; the buffer is null-terminated
recv_request:
    push rbx
    push rsi
    push r12
    push r13
    sub rsp, 40

    mov r12, rcx                    ; socket_id
    mov r13, rdx                    ; destination buffer
    xor ebx, ebx                    ; bytes received
    call get_ticks
    lea rsi, [rax + REQUEST_WAIT_MS]

.loop:
    mov rcx, r12
    lea rdx, [r13 + rbx]
    mov r8d, REQUEST_MAX
    sub r8, rbx
    jz .done
    call tcp_recv
    add rbx, rax
    mov byte [r13 + rbx], 0

    xor ecx, ecx
.scan:
    lea rdx, [rcx + 4]
    cmp rdx, rbx
    ja .incomplete
    cmp dword [r13 + rcx], 0x0A0D0A0D
    je .done
    inc rcx
    jmp .scan

.incomplete:
    call get_ticks
    cmp rax, rsi
    jae .done
    lea rcx, [network_rx_buffer]
    call wifi_recv_packet
    test rax, rax
    jz .idle
    lea rcx, [network_rx_buffer]
    mov rdx, rax
    call net_handle_packet
    jmp .loop
.idle:
    mov rcx, 1
    call sleep_ms
    jmp .loop

.done:
    mov rax, rbx
    add rsp, 40
    pop r13
    pop r12
    pop rsi
    pop rbx
    ret

os_send:
    ; RCX = Socket ID, RDX = Buffer, R8 = Length
    call tcp_send
    ret

os_close_socket:
    ; RCX = Socket ID
    call tcp_close
    ret

; Parse GET request path
parse_path:
    mov eax, [rdi]
    cmp eax, 0x20544547              ; "GET "
    je .is_get
    xor eax, eax
    ret
.is_get:
    add rdi, 4
    lea rsi, [path_buffer]
    xor ecx, ecx
.next:
    movzx eax, byte [rdi]
    test al, al
    jz .done
    cmp al, ' '
    je .done
    cmp al, '?'
    je .done
    cmp ecx, 1000
    jae .fail
    cmp al, '%'
    jne .plain
    
    ; URL Decode %20
    movzx edx, byte [rdi + 1]
    movzx r8d, byte [rdi + 2]
    call hex_byte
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
    mov byte [path_buffer], '/'
    mov byte [path_buffer + 1], 0
.ok:
    mov eax, 1
    ret
.fail:
    xor eax, eax
    ret

hex_byte:
    push rcx
    mov eax, edx
    call hex_val
    mov ecx, eax
    shl ecx, 4
    mov eax, r8d
    call hex_val
    or eax, ecx
    pop rcx
    ret

hex_val:
    cmp al, '0'
    jb .z
    cmp al, '9'
    jbe .d
    cmp al, 'A'
    jb .z
    cmp al, 'F'
    jbe .H
    cmp al, 'a'
    jb .z
    cmp al, 'f'
    ja .z
    sub al, 'a' - 10
    ret
.H:
    sub al, 'A' - 10
    ret
.d:
    sub al, '0'
    ret
.z:
    xor eax, eax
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

write_decimal:
    push rbx
    push rcx
    push rdx
    push rsi
    lea rsi, [digit_buf]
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
    dec rbx
    mov al, [rsi + rbx]
    stosb
    test rbx, rbx
    jnz .out
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; Try serving static file from FAT32 partition
try_static:
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    sub rsp, 1024

    ; Strip "frontend\static" or "frontend/static" prefix if path starts with it
    ; Typically path_buffer is like "/Plane Icons/737.png" which already matches root of our partition!
    ; But if the router prepends "frontend\static", we skip it.
    lea rsi, [path_buffer]
    
    ; Verify path traversal security
.dot:
    cmp byte [rsi], 0
    je .okdots
    cmp word [rsi], '..'
    je .fail
    inc rsi
    jmp .dot
.okdots:
    lea rsi, [path_buffer]

    ; 1. Open File via FAT32
    mov rcx, rsi                    ; Path
    call fat32_open                 ; Returns Cluster in EAX, Size in EDX
    test rax, rax
    jz .fail

    mov [file_cluster], eax
    mov [file_size], edx

    ; Read the first chunk before promising anything in the header
    mov r12d, edx                   ; r12d = bytes left
    call .read_chunk
    test eax, eax
    jz .fail

    ; 2. Determine Content Type
    lea rsi, [path_buffer]
    call choose_ctype               ; Returns pointer to ctype string in RAX
    mov [ctype_ptr], rax

    ; 3. Build HTTP Header
    lea rdi, [response_buffer]
    lea rsi, [http_ok_type]
    mov rcx, http_ok_type_len
    rep movsb

    ; Write Content-Type
    mov rsi, [ctype_ptr]
.ctype_cp:
    lodsb
    test al, al
    jz .ctype_done
    stosb
    jmp .ctype_cp
.ctype_done:

    ; Content-Length tag
    lea rsi, [http_len_tag]
    mov rcx, http_len_tag_len
    rep movsb

    ; Write File Size decimal
    mov eax, [file_size]
    call write_decimal

    ; Write HTTP footer
    lea rsi, [http_footer]
    mov rcx, footer_len
    rep movsb

    ; 4. Send Header
    mov rcx, [client_socket]
    lea rdx, [response_buffer]
    mov r8, rdi
    sub r8, rdx                     ; Header size
    call tcp_send_header

    ; 5. Send the first chunk, then read and send the rest
.send_loop:
    mov rcx, [client_socket]
    lea rdx, [file_temp_buffer]
    mov r8, r13
    call os_send
    test rax, rax
    jz .done                        ; client went away
    sub r12d, r13d
    jz .done
    call .read_chunk
    test eax, eax
    jnz .send_loop
    ; Read error: closing early tells the client the file is incomplete

.done:
    add rsp, 1024
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    ret

; Read up to FILE_CHUNK bytes of the R12D that remain, and advance
; file_cluster. R13 = chunk size, EAX = 1 on success.
.read_chunk:
    mov r13d, FILE_CHUNK
    cmp r12d, r13d
    cmovb r13d, r12d
    lea r8, [file_temp_buffer]
    mov ecx, [file_cluster]
    mov edx, r13d
    call fat32_read
    mov [file_cluster], edx
    cmp rax, r13
    sete al
    movzx eax, al
    ret

.fail:
    ; Send 404
    mov rcx, [client_socket]
    lea rdx, [http_404]
    mov r8, http_404_len
    call os_send
    jmp .done

; Select Content-Type based on extension
choose_ctype:
    push rsi
    ; Find end of path
    mov rdi, rsi
    xor rcx, rcx
.find_end:
    cmp byte [rdi + rcx], 0
    je .found_end
    inc rcx
    jmp .find_end
.found_end:
    lea rsi, [rdi + rcx]            ; Pointer to end

    ; Check last 4 bytes (e.g. ".svg", ".png")
    cmp rcx, 4
    jb .binary

    mov eax, [rsi - 4]
    cmp eax, '.svg'                 ; ".svg" in little endian is 0x6776732E
    je .svg
    cmp eax, '.png'                 ; ".png" is 0x676E702E
    je .png
    cmp eax, '.jpg'
    je .jpg

.binary:
    lea rax, [ctype_bin]
    pop rsi
    ret
.svg:
    lea rax, [ctype_svg]
    pop rsi
    ret
.png:
    lea rax, [ctype_png]
    pop rsi
    ret
.jpg:
    lea rax, [ctype_jpg]
    pop rsi
    ret

section .data
align 8
client_socket dq 0
client_socket_id dd 0
file_cluster dd 0
file_size dd 0
ctype_ptr dq 0

http_header db "HTTP/1.1 200 OK", 13, 10
            db "Content-Type: text/html; charset=utf-8", 13, 10
            db "Content-Length: "

http_ok_type db "HTTP/1.1 200 OK", 13, 10
             db "Content-Type: "

http_len_tag db 13, 10, "Content-Length: "

http_footer db 13, 10
            db "Connection: close", 13, 10
            db 13, 10

http_404 db "HTTP/1.1 404 Not Found", 13, 10
         db "Content-Type: text/plain", 13, 10
         db "Content-Length: 9", 13, 10
         db "Connection: close", 13, 10, 13, 10
         db "Not Found"
http_404_len equ $ - http_404

ctype_svg db "image/svg+xml", 0
ctype_png db "image/png", 0
ctype_jpg db "image/jpeg", 0
ctype_bin db "application/octet-stream", 0

msg_http_start db "HTTP: Web server listening on port 8091...", 13, 10, 0
msg_http_err   db "HTTP: ERROR - Failed to bind port 8091!", 13, 10, 0

section .bss
alignb 16
request_buffer resb REQUEST_MAX + 1
response_buffer resb 4096           ; Buffer for HTTP headers
path_buffer resb 1024
digit_buf resb 32
page_content resq 1
page_length resq 1

alignb 4096
file_temp_buffer resb FILE_CHUNK
