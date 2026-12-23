; ==============================================================================
; x86-24scope OS - HTTP Server
;
; One polled event loop serves up to HTTP_SLOTS connections at once. Each slot
; moves through READING (collecting the request) and SENDING (streaming the
; response in CHUNK_SIZE pieces), and TCP sends never block, so a slow or
; stalled visitor only holds up their own slot. Connections beyond the slots
; wait in the TCP layer until one frees up.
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
extern tcp_send_start
extern tcp_send_status
extern tcp_alive
extern tcp_recv
extern tcp_close
extern tcp_poll
extern dhcp_poll
extern wifi_recv_packet
extern net_handle_packet
extern network_rx_buffer
extern con_puts
extern con_heartbeat
extern serial_puts
extern sleep_ms
extern get_ticks

HTTP_PORT        equ 8091
HTTP_SLOTS       equ 32
CHUNK_SIZE       equ 65536          ; must be a multiple of the FAT cluster size
REQUEST_MAX      equ 2047
REQUEST_WAIT_MS  equ 5000           ; time allowed for the rest of a request
PIECE_WAIT_MS    equ 20000          ; each piece must be acknowledged within this:
                                    ; a reader slower than ~3 KB/s is dropped, so
                                    ; trickling readers cannot hold slots forever
RX_BATCH         equ 32             ; packets handled per loop before serving

TX_BUSY          equ 1
TX_DONE          equ 2

; Slot states
SLOT_FREE        equ 0
SLOT_READING     equ 1
SLOT_SENDING     equ 2

; Slot layout
SL_STATE    equ 0       ; byte
SL_HEAD     equ 1       ; byte: HEAD request, send headers only
SL_SOCK     equ 4       ; dword: TCP socket id
SL_REQLEN   equ 8       ; dword: request bytes received
SL_CLUSTER  equ 12      ; dword: next FAT cluster to read
SL_LEFT     equ 16      ; dword: file bytes not yet read
SL_DEADLINE equ 24      ; qword: tick by which the request, or the piece
                        ; being sent, must be complete
SL_CTYPE    equ 32      ; qword: Content-Type string
SL_BUF      equ 40      ; qword: this slot's file chunk buffer
SL_HDR      equ 64      ; 256 bytes: response header
SL_REQ      equ 320     ; REQUEST_MAX + 1 bytes: request, NUL-terminated
SL_PATH     equ 2368    ; 1024 bytes: decoded path
SLOT_SIZE   equ 4096

http_server_start:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, 32

    lea rcx, [msg_http_start]
    call con_puts
    lea rcx, [msg_http_start]
    call serial_puts

    mov rcx, HTTP_PORT
    call tcp_listen
    test rax, rax
    jz .error

    ; Give every slot its own chunk buffer
    lea rax, [slots]
    lea rdx, [chunk_bufs]
    mov ecx, HTTP_SLOTS
.init:
    mov byte [rax + SL_STATE], SLOT_FREE
    mov [rax + SL_BUF], rdx
    add rax, SLOT_SIZE
    add rdx, CHUNK_SIZE
    dec ecx
    jnz .init

.loop:
    call con_heartbeat              ; blink liveness indicator
    call dhcp_poll                  ; keep trying if boot got no lease
    xor ebx, ebx                    ; ebx = 1 if anything happened

    mov r12d, RX_BATCH
.rx:
    lea rcx, [network_rx_buffer]
    call wifi_recv_packet
    test rax, rax
    jz .rx_done
    lea rcx, [network_rx_buffer]
    mov rdx, rax
    call net_handle_packet
    mov ebx, 1
    dec r12d
    jnz .rx
.rx_done:
    call tcp_poll                   ; transmit queued data, resend lost FINs
    call http_accept
    or ebx, eax
    call http_service
    or ebx, eax

    ; Sleep 1 ms only when there was nothing to do
    test ebx, ebx
    jnz .loop
    mov rcx, 1
    call sleep_ms
    jmp .loop

.error:
    lea rcx, [msg_http_err]
    call con_puts
    lea rcx, [msg_http_err]
    call serial_puts
    add rsp, 32
    pop r12
    pop rbx
    pop rbp
    ret

; Hand a connection with a request waiting to a free slot.
; EAX = 1 if one was accepted
http_accept:
    push rbx
    sub rsp, 32
    lea rbx, [slots]
    mov ecx, HTTP_SLOTS
.find:
    cmp byte [rbx + SL_STATE], SLOT_FREE
    je .have_slot
    add rbx, SLOT_SIZE
    dec ecx
    jnz .find
    xor eax, eax                    ; all busy: connections wait in TCP
    jmp .done
.have_slot:
    mov ecx, HTTP_PORT
    lea rdx, [accept_id]
    call tcp_accept
    test rax, rax
    jz .done
    mov eax, [accept_id]
    mov [rbx + SL_SOCK], eax
    mov dword [rbx + SL_REQLEN], 0
    mov byte [rbx + SL_HEAD], 0
    mov byte [rbx + SL_REQ], 0
    call get_ticks
    add rax, REQUEST_WAIT_MS
    mov [rbx + SL_DEADLINE], rax
    mov byte [rbx + SL_STATE], SLOT_READING
    mov eax, 1
.done:
    add rsp, 32
    pop rbx
    ret

; Move every busy slot along. EAX = 1 if any made progress
http_service:
    push rbx
    push r12
    push r13
    sub rsp, 32
    lea rbx, [slots]
    mov r12d, HTTP_SLOTS
    xor r13d, r13d
.next:
    mov al, [rbx + SL_STATE]
    cmp al, SLOT_READING
    jne .not_reading
    call slot_read
    or r13d, eax
    jmp .skip
.not_reading:
    cmp al, SLOT_SENDING
    jne .skip
    call slot_send
    or r13d, eax
.skip:
    add rbx, SLOT_SIZE
    dec r12d
    jnz .next
    mov eax, r13d
    add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

; Collect request bytes until the blank line that ends the headers, the
; buffer fills, or the deadline passes. RBX = slot. EAX = 1 on progress
slot_read:
    push rsi
    push rdi
    push r12
    sub rsp, 32

    mov r12d, [rbx + SL_REQLEN]
    mov ecx, [rbx + SL_SOCK]
    lea rdx, [rbx + SL_REQ + r12]
    mov r8d, REQUEST_MAX
    sub r8d, r12d
    jz .complete                    ; buffer full: the request line is in it
    call tcp_recv
    test eax, eax
    jz .no_data
    add r12d, eax
    mov [rbx + SL_REQLEN], r12d
    mov byte [rbx + SL_REQ + r12], 0

    ; Look for CR LF CR LF
    xor ecx, ecx
.scan:
    lea edx, [ecx + 4]
    cmp edx, r12d
    ja .progress
    cmp dword [rbx + SL_REQ + rcx], 0x0A0D0A0D
    je .complete
    inc ecx
    jmp .scan
.progress:
    mov eax, 1
    jmp .done

.no_data:
    mov ecx, [rbx + SL_SOCK]
    call tcp_alive
    test eax, eax
    jz .drop                        ; peer reset or vanished
    call get_ticks
    cmp rax, [rbx + SL_DEADLINE]
    jb .idle
    test r12d, r12d                 ; out of time: use what arrived, if anything
    jz .drop
.complete:
    call handle_request
    mov eax, 1
    jmp .done
.drop:
    call slot_close
    mov eax, 1
    jmp .done
.idle:
    xor eax, eax
.done:
    add rsp, 32
    pop r12
    pop rdi
    pop rsi
    ret

; Once the previous piece is acknowledged, send the next, or close when the
; response is complete. RBX = slot. EAX = 1 on progress
slot_send:
    push r12
    sub rsp, 32
    mov ecx, [rbx + SL_SOCK]
    call tcp_send_status
    cmp eax, TX_BUSY
    je .busy
    cmp eax, TX_DONE
    jne .close                      ; failed: the peer went away
    mov r12d, [rbx + SL_LEFT]
    test r12d, r12d
    jz .close                       ; everything sent

    call read_chunk                 ; EAX = bytes read, 0 on error
    test eax, eax
    jz .close                       ; closing early tells the client it is cut short
    mov ecx, [rbx + SL_SOCK]
    xor edx, edx                    ; no header this time
    xor r8d, r8d
    mov r9, [rbx + SL_BUF]
    mov r10d, eax
    call tcp_send_start
    call set_piece_deadline
    mov eax, 1
    jmp .done
.busy:
    call get_ticks
    cmp rax, [rbx + SL_DEADLINE]
    jb .idle
    lea rcx, [msg_too_slow]
    call serial_puts
.close:
    call slot_close
    mov eax, 1
    jmp .done
.idle:
    xor eax, eax
.done:
    add rsp, 32
    pop r12
    ret

; RBX = slot. The piece just queued must be acknowledged by PIECE_WAIT_MS
set_piece_deadline:
    sub rsp, 40
    call get_ticks
    add rax, PIECE_WAIT_MS
    mov [rbx + SL_DEADLINE], rax
    add rsp, 40
    ret

; RBX = slot
slot_close:
    sub rsp, 40
    mov ecx, [rbx + SL_SOCK]
    call tcp_close
    mov byte [rbx + SL_STATE], SLOT_FREE
    add rsp, 40
    ret

; Read the next piece of the file into the slot's buffer.
; RBX = slot. EAX = bytes read (min(CHUNK_SIZE, bytes left)), 0 on error
read_chunk:
    push r12
    sub rsp, 32
    mov r12d, CHUNK_SIZE
    cmp r12d, [rbx + SL_LEFT]
    cmova r12d, [rbx + SL_LEFT]
    mov ecx, [rbx + SL_CLUSTER]
    mov edx, r12d
    mov r8, [rbx + SL_BUF]
    call fat32_read
    cmp eax, r12d
    jne .fail
    mov [rbx + SL_CLUSTER], edx
    sub [rbx + SL_LEFT], r12d
    mov eax, r12d
    jmp .done
.fail:
    xor eax, eax
.done:
    add rsp, 32
    pop r12
    ret

; Parse the request in the slot and start the response. RBX = slot
handle_request:
    push rsi
    push rdi
    push r12
    push r13
    sub rsp, 40

    mov byte [rbx + SL_STATE], SLOT_SENDING
    mov dword [rbx + SL_LEFT], 0

    lea rdi, [rbx + SL_REQ]
    call parse_path
    test eax, eax
    jz .bad_request

    lea rsi, [rbx + SL_PATH]
    call path_is_root
    test eax, eax
    jnz .index
    lea rsi, [rbx + SL_PATH]
    call path_is_radar
    test eax, eax
    jnz .radar
    jmp .static

.index:
    call index_html
    jmp .page
.radar:
    call radar_html
.page:
    ; The pages are read-only data, so slots can send them directly
    mov r12, rax                    ; body
    mov r13, rdx                    ; length
    lea rsi, [ctype_html]
    mov rax, r13
    call build_header               ; R8 = header length
    cmp byte [rbx + SL_HEAD], 0
    je .send_page
    xor r13d, r13d
.send_page:
    mov ecx, [rbx + SL_SOCK]
    lea rdx, [rbx + SL_HDR]
    mov r9, r12
    mov r10, r13
    call tcp_send_start
    jmp .done

.static:
    ; Reject "..", backslashes, colons and control characters
    lea rsi, [rbx + SL_PATH]
.scan:
    movzx eax, byte [rsi]
    test al, al
    jz .scanned
    cmp al, 0x20
    jb .not_found
    cmp al, '\'
    je .not_found
    cmp al, ':'
    je .not_found
    cmp word [rsi], '..'
    je .not_found
    inc rsi
    jmp .scan
.scanned:
    ; Only the asset types the site uses. This keeps the loader, firmware
    ; and anything else on the boot partition private.
    call choose_ctype
    test rax, rax
    jz .not_found
    mov [rbx + SL_CTYPE], rax

    lea rcx, [rbx + SL_PATH]
    call fat32_open                 ; EAX = first cluster, EDX = size
    test eax, eax
    jz .not_found
    mov [rbx + SL_CLUSTER], eax
    mov [rbx + SL_LEFT], edx
    mov r13d, edx                   ; R13 = file size

    ; Read the first piece before promising anything in the header
    xor r12d, r12d                  ; R12 = first piece length
    cmp byte [rbx + SL_HEAD], 0
    jne .header
    test r13d, r13d
    jz .header
    call read_chunk
    test eax, eax
    jz .not_found
    mov r12d, eax
.header:
    mov rsi, [rbx + SL_CTYPE]
    mov eax, r13d
    call build_header
    cmp byte [rbx + SL_HEAD], 0
    je .send_file
    mov dword [rbx + SL_LEFT], 0    ; HEAD: headers only
.send_file:
    mov ecx, [rbx + SL_SOCK]
    lea rdx, [rbx + SL_HDR]
    mov r9, [rbx + SL_BUF]
    mov r10d, r12d
    call tcp_send_start
    jmp .done

.bad_request:
    lea rdx, [http_400]
    mov r8d, http_400_len
    jmp .canned
.not_found:
    mov dword [rbx + SL_LEFT], 0
    lea rdx, [http_404]
    mov r8d, http_404_len
.canned:
    mov ecx, [rbx + SL_SOCK]
    xor r9d, r9d
    xor r10d, r10d
    call tcp_send_start

.done:
    call set_piece_deadline
    add rsp, 40
    pop r13
    pop r12
    pop rdi
    pop rsi
    ret

; Write the 200 response header into the slot.
; RBX = slot, RSI = Content-Type string, RAX = Content-Length. R8 = length
build_header:
    push rsi
    push rdi
    push rax
    lea rdi, [rbx + SL_HDR]
    push rsi
    lea rsi, [http_ok_type]
    mov ecx, http_ok_type_len
    rep movsb
    pop rsi
.ctype:
    lodsb
    test al, al
    jz .ctype_done
    stosb
    jmp .ctype
.ctype_done:
    lea rsi, [http_len_tag]
    mov ecx, http_len_tag_len
    rep movsb
    pop rax
    call write_decimal
    lea rsi, [http_footer]
    mov ecx, http_footer_len
    rep movsb
    lea r8, [rbx + SL_HDR]
    sub rdi, r8
    mov r8, rdi
    pop rdi
    pop rsi
    ret

; Append RAX as decimal at RDI (advances RDI)
write_decimal:
    push rbx
    push rcx
    push rdx
    sub rsp, 32
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div rbx
    add dl, '0'
    mov [rsp + rcx], dl
    inc ecx
    test rax, rax
    jnz .div
.out:
    dec ecx
    mov al, [rsp + rcx]
    stosb
    test ecx, ecx
    jnz .out
    add rsp, 32
    pop rdx
    pop rcx
    pop rbx
    ret

; RDI = NUL-terminated request, RBX = slot. Decodes the path into SL_PATH.
; EAX = 1 on success, 0 for a malformed request.
parse_path:
    mov eax, [rdi]
    cmp eax, 0x20544547             ; "GET "
    je .is_get
    cmp eax, 0x44414548             ; "HEAD"
    jne .fail
    cmp byte [rdi + 4], ' '
    jne .fail
    mov byte [rbx + SL_HEAD], 1
    add rdi, 5
    jmp .parse_body
.is_get:
    add rdi, 4
.parse_body:
    lea rsi, [rbx + SL_PATH]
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
    jz .fail                        ; %00 would cut the path short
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
    mov byte [rbx + SL_PATH], '/'
    mov byte [rbx + SL_PATH + 1], 0
.ok:
    mov eax, 1
    ret
.fail:
    xor eax, eax
    ret

; EAX = character. Returns its hex value, or -1 if it is not a hex digit.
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

; RBX = slot. RAX = Content-Type for the path's extension, or 0 if the
; extension is not one we serve.
choose_ctype:
    lea rdx, [rbx + SL_PATH]
    xor ecx, ecx
.len:
    cmp byte [rdx + rcx], 0
    je .got
    inc ecx
    jmp .len
.got:
    cmp ecx, 4
    jb .none
    mov eax, [rdx + rcx - 4]
    or eax, 0x20202000              ; lower-case the letters, keep the dot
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
    ret
.png:
    lea rax, [ctype_png]
    ret
.jpg:
    lea rax, [ctype_jpg]
    ret

section .data
align 8
accept_id dd 0

http_ok_type db "HTTP/1.1 200 OK", 13, 10
             db "Content-Type: "
http_ok_type_len equ $ - http_ok_type

http_len_tag db 13, 10, "Content-Length: "
http_len_tag_len equ $ - http_len_tag

http_footer db 13, 10
            db "X-Content-Type-Options: nosniff", 13, 10
            db "Connection: close", 13, 10
            db 13, 10
http_footer_len equ $ - http_footer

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

ctype_html db "text/html; charset=utf-8", 0
ctype_svg db "image/svg+xml", 0
ctype_png db "image/png", 0
ctype_jpg db "image/jpeg", 0

msg_http_start db "HTTP: Web server listening on port 8091...", 13, 10, 0
msg_http_err   db "HTTP: ERROR - Failed to bind port 8091!", 13, 10, 0
msg_too_slow   db "HTTP: client reading too slowly, dropping connection", 13, 10, 0

section .bss
alignb 4096
slots resb HTTP_SLOTS * SLOT_SIZE
chunk_bufs resb HTTP_SLOTS * CHUNK_SIZE
