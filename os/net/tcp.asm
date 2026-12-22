; ==============================================================================
; x86-24scope OS - Lightweight TCP Engine (server side)
;
; Single-threaded and polled. tcp_send blocks until the peer has acknowledged
; everything, so the caller's buffer doubles as the retransmit queue
; (go-back-N). Only in-order data is accepted; the peer resends the rest.
; ==============================================================================
bits 64
default rel

section .text

global tcp_init
global tcp_listen
global tcp_accept
global tcp_send
global tcp_send_header
global tcp_recv
global tcp_close
global tcp_handle_packet
global tcp_poll

extern ip_send
extern ip_get_checksum
extern dhcp_get_our_ip
extern serial_puts
extern pmm_alloc_page
extern wifi_recv_packet
extern net_handle_packet
extern get_ticks
extern sleep_ms

; TCP Socket States
TCP_STATE_CLOSED        equ 0
TCP_STATE_LISTEN        equ 1
TCP_STATE_SYN_RECEIVED  equ 2
TCP_STATE_ESTABLISHED   equ 3
TCP_STATE_CLOSE_WAIT    equ 4           ; peer sent FIN, we may still send
TCP_STATE_RESET         equ 5           ; peer sent RST, app has not closed yet
TCP_STATE_FIN_SENT      equ 6           ; app closed, waiting for our FIN to be acknowledged

; TCP flags
TCP_FLAG_FIN            equ 0x01
TCP_FLAG_SYN            equ 0x02
TCP_FLAG_RST            equ 0x04
TCP_FLAG_PSH            equ 0x08
TCP_FLAG_ACK            equ 0x10

; Socket structure
S_STATE     equ 0           ; byte
S_ACCEPTED  equ 1           ; byte: owned by the application
S_LPORT     equ 2           ; word
S_RPORT     equ 4           ; word
S_RIP       equ 8           ; dword
S_SND_NXT   equ 12          ; dword: next sequence number to send
S_RCV_NXT   equ 16          ; dword: next sequence number expected
S_RXBUF     equ 24          ; qword: receive page
S_RXW       equ 32          ; dword: receive write offset
S_RXR       equ 36          ; dword: receive read offset
S_SND_UNA   equ 40          ; dword: oldest unacknowledged sequence number
S_SND_WND   equ 44          ; dword: peer's receive window
S_TICK      equ 48          ; qword: last activity
S_DUPACKS   equ 56          ; dword: repeated ACKs, i.e. a segment went missing
S_TRIES     equ 60          ; byte: FIN retransmissions left

MAX_SOCKETS     equ 32
SOCKET_SIZE     equ 64
RXBUF_SIZE      equ 4096
TCP_MSS         equ 1400                ; keep under Ethernet MTU / ip_send buffer
TCP_MAX_FLIGHT  equ 16 * TCP_MSS
TCP_RTO_MS      equ 300
TCP_MAX_RETRY   equ 17              ; about 5 seconds

tcp_init:
    push rdi
    lea rdi, [tcp_sockets]
    mov ecx, MAX_SOCKETS * SOCKET_SIZE
    xor eax, eax
    rep stosb
    pop rdi
    ret

; ECX = socket id -> RAX = socket pointer
tcp_sock_ptr:
    mov eax, ecx
    shl eax, 6
    lea rdx, [tcp_sockets]
    add rax, rdx
    ret

; -> RAX = a CLOSED socket or 0
tcp_find_free:
    lea rax, [tcp_sockets]
    mov ecx, MAX_SOCKETS
.next:
    cmp byte [rax + S_STATE], TCP_STATE_CLOSED
    je .done
    add rax, SOCKET_SIZE
    dec ecx
    jnz .next
    xor eax, eax
.done:
    ret

; Start listening on a local port. RCX = Port. RAX = 1 ok
tcp_listen:
    push rbx
    mov ebx, ecx
    call tcp_find_free
    test rax, rax
    jz .done
    mov [rax + S_LPORT], bx
    mov byte [rax + S_STATE], TCP_STATE_LISTEN
    mov eax, 1
.done:
    pop rbx
    ret

; Accept a connection that already has request data waiting. Browsers open
; spare connections and leave them silent; handing those out would block the
; server on a request that never comes.
; RCX = Port, RDX = Output Socket ID pointer. RAX = 1 if accepted
tcp_accept:
    lea r9, [tcp_sockets]
    xor r8d, r8d
.next:
    mov al, [r9 + S_STATE]
    cmp al, TCP_STATE_ESTABLISHED
    je .candidate
    cmp al, TCP_STATE_CLOSE_WAIT
    jne .skip
.candidate:
    cmp byte [r9 + S_ACCEPTED], 0
    jne .skip
    cmp [r9 + S_LPORT], cx
    jne .skip
    mov eax, [r9 + S_RXW]
    cmp eax, [r9 + S_RXR]
    je .skip
    mov byte [r9 + S_ACCEPTED], 1
    mov [rdx], r8d
    mov eax, 1
    ret
.skip:
    add r9, SOCKET_SIZE
    inc r8d
    cmp r8d, MAX_SOCKETS
    jb .next
    xor eax, eax
    ret

; Hold back a response header so it shares segments with the body: the next
; tcp_send (or tcp_close) sends it first. The buffer must stay valid until then.
; RCX = Socket ID, RDX = Buffer, R8 = Length
tcp_send_header:
    mov [hdr_sock], ecx
    mov [hdr_ptr], rdx
    mov [hdr_len], r8
    ret

; Send data and wait until the peer has acknowledged all of it.
; RCX = Socket ID, RDX = Buffer pointer, R8 = Length
; RAX = body bytes sent, 0 on error
tcp_send:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
%define L_BODY  qword [rbp - 72]
%define L_BLEN  qword [rbp - 80]
%define L_HDR   qword [rbp - 88]
%define L_HLEN  qword [rbp - 96]
%define L_TIMER qword [rbp - 104]
%define L_UNA   dword [rbp - 112]
%define L_RETRY dword [rbp - 116]

    mov L_BODY, rdx
    mov L_BLEN, r8
    mov L_HDR, 0
    mov L_HLEN, 0
    cmp ecx, [hdr_sock]
    jne .no_header
    mov rax, [hdr_ptr]
    mov L_HDR, rax
    mov rax, [hdr_len]
    mov L_HLEN, rax
    mov dword [hdr_sock], -1
.no_header:
    call tcp_sock_ptr
    mov rbx, rax                    ; RBX = socket
    mov r14, L_HLEN
    add r14, L_BLEN                 ; R14 = total length
    mov r13d, [rbx + S_SND_NXT]     ; R13D = first sequence number
    xor r12d, r12d                  ; R12 = offset of next byte to transmit
    mov L_UNA, r13d
    mov L_RETRY, 0
    call get_ticks
    mov L_TIMER, rax

.loop:
    mov al, [rbx + S_STATE]
    cmp al, TCP_STATE_ESTABLISHED
    je .open
    cmp al, TCP_STATE_CLOSE_WAIT
    jne .error
.open:
    ; Progress?
    mov eax, [rbx + S_SND_UNA]
    cmp eax, L_UNA
    je .no_progress
    mov L_UNA, eax
    mov L_RETRY, 0
    mov dword [rbx + S_DUPACKS], 0
    call get_ticks
    mov L_TIMER, rax
.no_progress:
    mov r15d, L_UNA
    sub r15d, r13d                  ; R15 = acknowledged bytes
    cmp r15, r14
    jae .success
    cmp r12, r15                    ; an old timeout may have rewound too far
    jae .have_offset
    mov r12, r15
.have_offset:
    ; Three repeated ACKs: resend from the gap now instead of timing out.
    ; Once per gap; the counter restarts when the peer makes progress.
    cmp dword [rbx + S_DUPACKS], 3
    jl .no_gap
    mov dword [rbx + S_DUPACKS], -1000
    mov r12, r15
    call get_ticks
    mov L_TIMER, rax
.no_gap:
    cmp r12, r14
    je .poll                        ; all sent, waiting for ACKs

    ; Segment size = min(MSS, remaining), and it must fit the window whole
    ; unless nothing is in flight
    mov rcx, r14
    sub rcx, r12
    mov eax, TCP_MSS
    cmp rcx, rax
    cmova rcx, rax
    mov r8, r12
    sub r8, r15                     ; in flight
    mov eax, [rbx + S_SND_WND]
    mov edx, TCP_MAX_FLIGHT
    cmp eax, edx
    cmova eax, edx
    sub rax, r8                     ; usable window
    jle .poll
    cmp rcx, rax
    jbe .transmit
    test r8, r8
    jnz .poll
    mov rcx, rax
.transmit:
    mov rdi, rcx
    call .segment
    add r12, rdi
    lea eax, [r13d + r12d]
    mov ecx, eax
    sub ecx, [rbx + S_SND_NXT]
    jle .poll                       ; retransmission: SND_NXT already past it
    mov [rbx + S_SND_NXT], eax

.poll:
    lea rcx, [tcp_rx_buf]
    call wifi_recv_packet
    test rax, rax
    jz .idle
    lea rcx, [tcp_rx_buf]
    mov rdx, rax
    call net_handle_packet
    jmp .loop
.idle:
    call get_ticks
    sub rax, L_TIMER
    cmp rax, TCP_RTO_MS
    jae .timeout
    ; Keep transmitting while there is room; sleep only when blocked
    cmp r12, r14
    je .nap
    mov eax, r12d
    sub eax, r15d
    add eax, TCP_MSS
    cmp eax, TCP_MAX_FLIGHT
    ja .nap
    cmp eax, [rbx + S_SND_WND]
    jbe .loop
.nap:
    mov rcx, 1
    call sleep_ms
    jmp .loop

.timeout:
    inc L_RETRY
    cmp L_RETRY, TCP_MAX_RETRY
    ja .give_up
    call get_ticks
    mov L_TIMER, rax
    mov r12, r15                    ; go back to the first unacknowledged byte
    cmp dword [rbx + S_SND_WND], 0
    jne .loop
    mov edi, 1                      ; window probe
    call .segment
    mov eax, [rbx + S_SND_NXT]
    sub eax, r13d
    cmp rax, r15
    jne .loop
    inc dword [rbx + S_SND_NXT]
    jmp .loop

.give_up:
    lea rcx, [msg_tcp_timeout]
    call serial_puts
    mov byte [rbx + S_STATE], TCP_STATE_RESET
.error:
    xor eax, eax
    jmp .done
.success:
    mov rax, L_BLEN
.done:
    lea rsp, [rbp - 56]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret

; Transmit RDI bytes starting at stream offset R12, gathering header and body.
; Shares tcp_send's frame through RBP; keeps RBX, RDI, R12-R15.
.segment:
    push rdi
    push rdi
    sub rsp, 1456
    mov rdx, rdi                    ; bytes left to gather
    lea rdi, [rsp + 20]
    mov r8, r12                     ; stream offset
    mov rax, L_HLEN
    sub rax, r8
    jbe .from_body
    cmp rax, rdx
    cmova rax, rdx                  ; bytes taken from the header
    mov rsi, L_HDR
    add rsi, r8
    mov rcx, rax
    rep movsb
    add r8, rax
    sub rdx, rax
.from_body:
    mov rsi, L_BODY
    add rsi, r8
    sub rsi, L_HLEN
    mov rcx, rdx
    rep movsb

    mov rcx, rbx
    mov edx, TCP_FLAG_ACK | TCP_FLAG_PSH
    lea r8d, [r13d + r12d]          ; sequence number
    lea r9, [rsp]
    mov rax, [rsp + 1456]           ; payload length
    call tcp_emit
    add rsp, 1456
    pop rdi
    pop rdi
    ret

; Read from socket receive buffer
; RCX = Socket ID, RDX = Destination buffer, R8 = Max length. RAX = bytes read
tcp_recv:
    push rbx
    push rsi
    push rdi
    mov rdi, rdx
    call tcp_sock_ptr
    mov rbx, rax
    mov eax, [rbx + S_RXW]
    sub eax, [rbx + S_RXR]
    jz .done
    cmp rax, r8
    cmova rax, r8
    mov esi, [rbx + S_RXR]
    add [rbx + S_RXR], eax
    add rsi, [rbx + S_RXBUF]
    mov ecx, eax
    rep movsb
    mov ecx, [rbx + S_RXR]
    cmp ecx, [rbx + S_RXW]
    jne .done
    mov dword [rbx + S_RXR], 0      ; drained: reuse the buffer from the start
    mov dword [rbx + S_RXW], 0
.done:
    pop rdi
    pop rsi
    pop rbx
    ret

; Close connection. RCX = Socket ID
tcp_close:
    push rbx
    cmp ecx, [hdr_sock]
    jne .no_header
    push rcx                        ; header with no body: send it now
    xor edx, edx
    xor r8d, r8d
    call tcp_send
    pop rcx
.no_header:
    call tcp_sock_ptr
    mov rbx, rax
    mov al, [rbx + S_STATE]
    cmp al, TCP_STATE_ESTABLISHED
    je .send_fin
    cmp al, TCP_STATE_CLOSE_WAIT
    jne .closed
.send_fin:
    mov rcx, rbx
    mov edx, TCP_FLAG_FIN | TCP_FLAG_ACK
    call tcp_send_control
    mov byte [rbx + S_STATE], TCP_STATE_FIN_SENT ; tcp_poll resends it if lost
    mov byte [rbx + S_ACCEPTED], 0
    mov byte [rbx + S_TRIES], 8
    call get_ticks
    mov [rbx + S_TICK], rax
    pop rbx
    ret
.closed:
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
    mov byte [rbx + S_ACCEPTED], 0
    pop rbx
    ret

; Call regularly from the main loop: resend unacknowledged FINs
tcp_poll:
    push rbx
    push rsi
    push rdi
    call get_ticks
    mov rsi, rax
    lea rbx, [tcp_sockets]
    mov edi, MAX_SOCKETS
.next:
    cmp byte [rbx + S_STATE], TCP_STATE_FIN_SENT
    jne .skip
    mov rax, rsi
    sub rax, [rbx + S_TICK]
    cmp rax, TCP_RTO_MS
    jl .skip
    mov [rbx + S_TICK], rsi
    dec byte [rbx + S_TRIES]
    js .drop
    dec dword [rbx + S_SND_NXT]     ; same sequence number again
    mov rcx, rbx
    mov edx, TCP_FLAG_FIN | TCP_FLAG_ACK
    call tcp_send_control
    jmp .skip
.drop:
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
.skip:
    add rbx, SOCKET_SIZE
    dec edi
    jnz .next
    pop rdi
    pop rsi
    pop rbx
    ret

; Parse incoming TCP Packets
; RCX = TCP header, RDX = Segment length, R8d = Source IP, R9d = Destination IP
tcp_handle_packet:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
%define P_WND   dword [rbp - 60]
%define P_REPLY dword [rbp - 64]

    mov rsi, rcx                    ; RSI = header
    mov r13d, r8d                   ; R13D = source IP
    cmp edx, 20
    jb .done
    movzx eax, byte [rsi + 12]
    shr eax, 4
    shl eax, 2                      ; header length
    cmp eax, 20
    jb .done
    mov r12d, edx
    sub r12d, eax                   ; R12D = payload length
    jb .done
    lea rdi, [rsi + rax]            ; RDI = payload

    mov r14d, [rsi + 4]
    bswap r14d                      ; R14D = sequence number
    mov r15d, [rsi + 8]
    bswap r15d                      ; R15D = acknowledgement number
    movzx eax, word [rsi + 14]
    xchg al, ah
    mov P_WND, eax
    mov P_REPLY, 0

    ; Find the connection (all three of local port, remote port, remote IP)
    movzx ecx, word [rsi + 2]
    xchg cl, ch                     ; ECX = local port
    movzx edx, word [rsi + 0]
    xchg dl, dh                     ; EDX = remote port
    lea rbx, [tcp_sockets]
    mov eax, MAX_SOCKETS
.search:
    cmp byte [rbx + S_STATE], TCP_STATE_SYN_RECEIVED
    jb .search_next                 ; CLOSED or LISTEN
    cmp [rbx + S_LPORT], cx
    jne .search_next
    cmp [rbx + S_RPORT], dx
    jne .search_next
    cmp [rbx + S_RIP], r13d
    je .found
.search_next:
    add rbx, SOCKET_SIZE
    dec eax
    jnz .search

    ; ---- No such connection ----
    mov al, [rsi + 13]
    test al, TCP_FLAG_RST
    jnz .done
    test al, TCP_FLAG_SYN
    jnz .new_connection
    test al, TCP_FLAG_FIN
    jz .done
    ; FIN for a connection we already closed: acknowledge it so the peer can
    ; finish, using a throwaway socket
    sub rsp, SOCKET_SIZE
    mov rbx, rsp
    mov [rbx + S_LPORT], cx
    mov [rbx + S_RPORT], dx
    mov [rbx + S_RIP], r13d
    mov [rbx + S_SND_NXT], r15d
    lea eax, [r14d + r12d + 1]
    mov [rbx + S_RCV_NXT], eax
    mov rcx, rbx
    mov edx, TCP_FLAG_ACK
    call tcp_send_control
    jmp .done

.new_connection:
    test al, TCP_FLAG_ACK
    jnz .done
    ; Is anyone listening?
    lea rax, [tcp_sockets]
    mov r8d, MAX_SOCKETS
.listen_search:
    cmp byte [rax + S_STATE], TCP_STATE_LISTEN
    jne .listen_next
    cmp [rax + S_LPORT], cx
    je .listening
.listen_next:
    add rax, SOCKET_SIZE
    dec r8d
    jnz .listen_search
    jmp .done

.listening:
    mov r8d, ecx
    call tcp_find_free
    test rax, rax
    jnz .have_socket
    call tcp_reclaim_idle           ; table full: drop the oldest silent one
    test rax, rax
    jz .done
.have_socket:
    mov rbx, rax
    movzx ecx, word [rsi + 2]
    xchg cl, ch
    movzx edx, word [rsi + 0]
    xchg dl, dh
    mov [rbx + S_LPORT], cx
    mov [rbx + S_RPORT], dx
    mov [rbx + S_RIP], r13d
    mov byte [rbx + S_ACCEPTED], 0
    lea eax, [r14d + 1]
    mov [rbx + S_RCV_NXT], eax
    mov eax, P_WND
    mov [rbx + S_SND_WND], eax
    mov dword [rbx + S_RXW], 0
    mov dword [rbx + S_RXR], 0
    rdtsc                           ; varying initial sequence number
    mov [rbx + S_SND_NXT], eax
    mov [rbx + S_SND_UNA], eax
    mov dword [rbx + S_DUPACKS], 0
    call get_ticks
    mov [rbx + S_TICK], rax
    cmp qword [rbx + S_RXBUF], 0
    jne .have_buffer
    call pmm_alloc_page
    test rax, rax
    jz .done
    mov [rbx + S_RXBUF], rax
.have_buffer:
    mov byte [rbx + S_STATE], TCP_STATE_SYN_RECEIVED
    mov rcx, rbx
    mov edx, TCP_FLAG_SYN | TCP_FLAG_ACK
    call tcp_send_control
    jmp .done

    ; ---- Existing connection in RBX ----
.found:
    cmp byte [rbx + S_STATE], TCP_STATE_RESET
    je .done
    mov al, [rsi + 13]
    test al, TCP_FLAG_RST
    jnz .peer_reset

    test al, TCP_FLAG_SYN
    jz .not_syn
    lea eax, [r14d + 1]
    cmp eax, [rbx + S_RCV_NXT]
    jne .port_reused
    ; Repeated SYN: our SYN-ACK was lost
    cmp byte [rbx + S_STATE], TCP_STATE_SYN_RECEIVED
    jne .send_ack
    mov eax, [rbx + S_SND_UNA]
    mov [rbx + S_SND_NXT], eax
    mov rcx, rbx
    mov edx, TCP_FLAG_SYN | TCP_FLAG_ACK
    call tcp_send_control
    jmp .done
.port_reused:
    ; The peer forgot the old connection and is starting over. If the app
    ; still owns it, flag it and let the peer's next SYN through.
    cmp byte [rbx + S_ACCEPTED], 0
    jne .peer_reset
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
    movzx ecx, word [rbx + S_LPORT]
    mov al, [rsi + 13]
    jmp .new_connection

.peer_reset:
    cmp byte [rbx + S_ACCEPTED], 0
    jne .reset_owned
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
    jmp .done
.reset_owned:
    mov byte [rbx + S_STATE], TCP_STATE_RESET
    jmp .done

.not_syn:
    test al, TCP_FLAG_ACK
    jz .done
    cmp byte [rbx + S_STATE], TCP_STATE_SYN_RECEIVED
    jne .established
    cmp r15d, [rbx + S_SND_NXT]
    jne .done
    mov byte [rbx + S_STATE], TCP_STATE_ESTABLISHED
.established:
    cmp byte [rbx + S_STATE], TCP_STATE_FIN_SENT
    je .no_tick                     ; TICK is the FIN resend timer now
    call get_ticks
    mov [rbx + S_TICK], rax
.no_tick:

    ; Acknowledgement: SND_UNA < ack <= SND_NXT (modulo 2^32)
    mov eax, [rbx + S_SND_NXT]
    sub eax, r15d
    js .ack_done
    mov eax, r15d
    sub eax, [rbx + S_SND_UNA]
    js .ack_done                    ; old duplicate: ignore its window too
    jnz .new_ack
    test r12d, r12d
    jnz .new_ack
    cmp r15d, [rbx + S_SND_NXT]
    je .new_ack                     ; nothing outstanding
    inc dword [rbx + S_DUPACKS]
.new_ack:
    mov [rbx + S_SND_UNA], r15d
    mov eax, P_WND
    mov [rbx + S_SND_WND], eax
.ack_done:

    ; Payload
    cmp r14d, [rbx + S_RCV_NXT]
    je .in_order
    mov P_REPLY, 1                  ; duplicate, gap or keepalive: re-ACK
    jmp .reply
.in_order:
    test r12d, r12d
    jz .check_fin
    mov P_REPLY, 1
    mov eax, [rbx + S_RXW]
    lea ecx, [eax + r12d]
    cmp ecx, RXBUF_SIZE
    ja .reply                       ; no room: do not acknowledge it
    mov [rbx + S_RXW], ecx
    add [rbx + S_RCV_NXT], r12d
    xchg rsi, rdi                   ; RSI = payload, RDI = header (saved)
    push rdi
    mov rdi, [rbx + S_RXBUF]
    add rdi, rax
    mov ecx, r12d
    rep movsb
    pop rsi
.check_fin:
    test byte [rsi + 13], TCP_FLAG_FIN
    jz .reply
    cmp byte [rbx + S_STATE], TCP_STATE_FIN_SENT
    jne .open_side
    inc dword [rbx + S_RCV_NXT]     ; both sides closed
    mov P_REPLY, 1
    jmp .reply
.open_side:
    cmp byte [rbx + S_STATE], TCP_STATE_ESTABLISHED
    jne .reply
    inc dword [rbx + S_RCV_NXT]
    mov byte [rbx + S_STATE], TCP_STATE_CLOSE_WAIT
    mov P_REPLY, 1
    ; A connection that never asked for anything can be closed right away
    cmp byte [rbx + S_ACCEPTED], 0
    jne .reply
    mov eax, [rbx + S_RXW]
    cmp eax, [rbx + S_RXR]
    jne .reply
    mov rcx, rbx
    mov edx, TCP_FLAG_FIN | TCP_FLAG_ACK
    call tcp_send_control
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
    jmp .done

.reply:
    cmp P_REPLY, 0
    je .replied
.send_ack:
    mov rcx, rbx
    mov edx, TCP_FLAG_ACK
    call tcp_send_control
.replied:
    ; Our FIN is acknowledged: done. Anything later is handled statelessly.
    cmp byte [rbx + S_STATE], TCP_STATE_FIN_SENT
    jne .done
    mov eax, [rbx + S_SND_UNA]
    cmp eax, [rbx + S_SND_NXT]
    jne .done
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
.done:
    lea rsp, [rbp - 56]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret

; Reset and free the longest-idle connection the application does not own.
; RAX = socket or 0
tcp_reclaim_idle:
    push rbx
    xor ebx, ebx
    lea rax, [tcp_sockets]
    mov ecx, MAX_SOCKETS
.next:
    cmp byte [rax + S_STATE], TCP_STATE_SYN_RECEIVED
    jb .skip
    cmp byte [rax + S_ACCEPTED], 0
    jne .skip
    mov rdx, [rax + S_TICK]
    test rbx, rbx
    jz .take
    cmp rdx, [rbx + S_TICK]
    jae .skip
.take:
    mov rbx, rax
.skip:
    add rax, SOCKET_SIZE
    dec ecx
    jnz .next
    test rbx, rbx
    jz .done
    mov rcx, rbx
    mov edx, TCP_FLAG_RST | TCP_FLAG_ACK
    call tcp_send_control
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
.done:
    mov rax, rbx
    pop rbx
    ret

; Send a segment without data. RCX = Socket pointer, RDX = Flags
tcp_send_control:
    push rbx
    push r12
    sub rsp, 32
    mov rbx, rcx
    mov r12d, edx
    mov r8d, [rbx + S_SND_NXT]
    lea r9, [rsp]
    xor eax, eax
    test edx, TCP_FLAG_SYN
    jz .emit
    ; Advertise our MSS (option kind 2, length 4)
    mov dword [rsp + 20], 0x00000402 | ((TCP_MSS >> 8) << 16) | ((TCP_MSS & 0xFF) << 24)
    mov eax, 4
.emit:
    call tcp_emit
    test r12d, TCP_FLAG_SYN | TCP_FLAG_FIN
    jz .done
    inc dword [rbx + S_SND_NXT]
.done:
    add rsp, 32
    pop r12
    pop rbx
    ret

; Fill in the 20-byte header at R9, checksum it and send.
; RCX = Socket pointer, EDX = Flags, R8D = Sequence number,
; R9 = segment buffer, RAX = bytes following the header (options when SYN)
tcp_emit:
    push rbx
    push rsi
    push rdi
    mov rbx, rcx
    mov rsi, r9
    lea rdi, [rax + 20]             ; segment length

    mov byte [rsi + 12], 0x50
    test edx, TCP_FLAG_SYN
    jz .no_options
    mov byte [rsi + 12], 0x60
.no_options:
    mov [rsi + 13], dl
    mov ax, [rbx + S_LPORT]
    xchg al, ah
    mov [rsi + 0], ax
    mov ax, [rbx + S_RPORT]
    xchg al, ah
    mov [rsi + 2], ax
    bswap r8d
    mov [rsi + 4], r8d
    mov eax, [rbx + S_RCV_NXT]
    bswap eax
    mov [rsi + 8], eax
    mov word [rsi + 14], ((RXBUF_SIZE & 0xFF) << 8) | (RXBUF_SIZE >> 8)
    mov dword [rsi + 16], 0         ; checksum, urgent pointer

    mov rcx, rsi
    mov rdx, rdi
    mov r8d, [rbx + S_RIP]
    call tcp_calculate_checksum
    mov [rsi + 16], ax

    mov ecx, [rbx + S_RIP]
    mov edx, 6
    mov r8, rsi
    mov r9, rdi
    call ip_send
    pop rdi
    pop rsi
    pop rbx
    ret

; Calculate TCP Checksum (includes pseudo-header)
; RCX = TCP segment pointer
; RDX = TCP segment length (header + payload)
; R8d = Destination IP address
tcp_calculate_checksum:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    sub rsp, 64

    mov rsi, rcx                    ; rsi = TCP Start
    mov r12, rdx                    ; r12 = TCP Length
    mov r13d, r8d                   ; r13d = Dest IP

    ; Build 12-byte pseudo-header on stack
    lea rdi, [rsp + 0]
    
    ; Source IP
    call dhcp_get_our_ip
    mov [rdi + 0], eax

    ; Destination IP
    mov [rdi + 4], r13d

    ; Reserved (0x00) + Protocol (0x06 = TCP)
    mov byte [rdi + 8], 0
    mov byte [rdi + 9], 6

    ; TCP Length (big endian)
    mov rax, r12
    xchg al, ah
    mov [rdi + 10], ax

    ; 1. Compute Checksum of Pseudo-Header (12 bytes)
    lea rcx, [rsp + 0]
    mov rdx, 12
    call ip_get_checksum
    not ax                          ; ip_get_checksum returns NOT of sum, so invert back!
    movzx r11d, ax                  ; r11d = pseudo checksum sum

    ; 2. Compute Checksum of TCP Header + Payload
    mov rcx, rsi
    mov rdx, r12
    call ip_get_checksum
    not ax
    movzx eax, ax

    ; Add them together
    add eax, r11d

    ; Fold 32-bit to 16-bit
.fold:
    mov ebx, eax
    shr ebx, 16
    and eax, 0xFFFF
    add eax, ebx
    cmp eax, 0xFFFF
    ja .fold

    not ax                          ; Final ones' complement
    
    add rsp, 64
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret

section .data
align 8
hdr_ptr dq 0
hdr_len dq 0
hdr_sock dd -1
msg_tcp_timeout db "TCP: peer stopped responding, dropping connection", 13, 10, 0

section .bss
alignb 16
tcp_sockets resb MAX_SOCKETS * SOCKET_SIZE
tcp_rx_buf resb 2048
