; ==============================================================================
; x86-24scope OS - Lightweight TCP Engine (server side)
;
; Single-threaded and polled, but sends never block: tcp_send_start hands a
; socket a header and a body, and tcp_poll pushes every socket's data out as
; the peer's window allows. The caller's buffers double as the retransmit
; queue (go-back-N), so they must stay untouched until tcp_send_status says
; TX_DONE or TX_FAILED. Only in-order data is accepted; the peer resends the
; rest.
; ==============================================================================
bits 64
default rel

section .text

global tcp_init
global tcp_listen
global tcp_accept
global tcp_send_start
global tcp_send_status
global tcp_alive
global tcp_recv
global tcp_close
global tcp_handle_packet
global tcp_poll

extern ip_send
extern ip_get_checksum
extern dhcp_get_our_ip
extern serial_puts
extern pmm_alloc_page
extern get_ticks

; TCP Socket States
TCP_STATE_CLOSED        equ 0
TCP_STATE_LISTEN        equ 1
TCP_STATE_SYN_RECEIVED  equ 2
TCP_STATE_ESTABLISHED   equ 3
TCP_STATE_CLOSE_WAIT    equ 4           ; peer sent FIN, we may still send
TCP_STATE_RESET         equ 5           ; peer sent RST, app has not closed yet
TCP_STATE_FIN_SENT      equ 6           ; app closed, waiting for our FIN to be acknowledged

; Send progress, as reported by tcp_send_status
TX_IDLE                 equ 0
TX_BUSY                 equ 1
TX_DONE                 equ 2
TX_FAILED               equ 3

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
; Outgoing stream: header bytes first, then body bytes
S_TX_STATE  equ 64          ; byte: TX_*
S_TX_HLEN   equ 68          ; dword
S_TX_HDR    equ 72          ; qword
S_TX_BODY   equ 80          ; qword
S_TX_TOTAL  equ 88          ; dword: header + body length
S_TX_BASE   equ 92          ; dword: sequence number of the first byte
S_TX_OFF    equ 96          ; dword: stream offset of the next byte to transmit
S_TX_UNA    equ 100         ; dword: SND_UNA when progress was last seen
S_TX_RETRY  equ 104         ; dword: timeouts without progress
S_TX_TIMER  equ 112         ; qword: tick of the last progress or retransmission

MAX_SOCKETS     equ 64                  ; room for 32 HTTP slots plus waiting connections
SOCKET_SIZE     equ 128
SOCKET_SHIFT    equ 7
RXBUF_SIZE      equ 4096
TCP_MSS         equ 1400                ; keep under Ethernet MTU / ip_send buffer
TCP_MAX_FLIGHT  equ 16 * TCP_MSS
TCP_RTO_MS      equ 300
TCP_MAX_RETRY   equ 17              ; about 5 seconds without progress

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
    shl eax, SOCKET_SHIFT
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
; spare connections and leave them silent; handing those out would tie up a
; server slot on a request that never comes.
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

; RCX = Socket ID. EAX = 1 while data can still be sent on it
tcp_alive:
    call tcp_sock_ptr
    mov dl, [rax + S_STATE]
    xor eax, eax
    cmp dl, TCP_STATE_ESTABLISHED
    je .yes
    cmp dl, TCP_STATE_CLOSE_WAIT
    jne .done
.yes:
    mov eax, 1
.done:
    ret

; Queue a header and a body to send; returns at once. Both buffers must stay
; valid and unchanged until tcp_send_status reports TX_DONE or TX_FAILED.
; RCX = Socket ID, RDX = header, R8 = header length, R9 = body, R10 = body length
tcp_send_start:
    push rbx
    mov r11, rdx
    call tcp_sock_ptr
    mov rbx, rax
    mov [rbx + S_TX_HDR], r11
    mov [rbx + S_TX_HLEN], r8d
    mov [rbx + S_TX_BODY], r9
    lea eax, [r8d + r10d]
    mov [rbx + S_TX_TOTAL], eax
    mov eax, [rbx + S_SND_NXT]
    mov [rbx + S_TX_BASE], eax
    mov [rbx + S_TX_UNA], eax
    mov dword [rbx + S_TX_OFF], 0
    mov dword [rbx + S_TX_RETRY], 0
    mov dword [rbx + S_DUPACKS], 0
    call get_ticks
    mov [rbx + S_TX_TIMER], rax
    mov byte [rbx + S_TX_STATE], TX_BUSY
    mov rcx, rbx
    call tcp_tx_pump                ; get the first segments out now
    pop rbx
    ret

; RCX = Socket ID. EAX = TX_IDLE, TX_BUSY, TX_DONE or TX_FAILED
tcp_send_status:
    call tcp_sock_ptr
    movzx eax, byte [rax + S_TX_STATE]
    ret

; Advance one socket's outgoing stream: note acknowledgements, transmit what
; the window allows, and retransmit after a timeout. RCX = socket pointer.
tcp_tx_pump:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8

    mov rbx, rcx                    ; RBX = socket
    cmp byte [rbx + S_TX_STATE], TX_BUSY
    jne .ret
    mov al, [rbx + S_STATE]
    cmp al, TCP_STATE_ESTABLISHED
    je .open
    cmp al, TCP_STATE_CLOSE_WAIT
    jne .fail
.open:
    mov r13d, [rbx + S_TX_BASE]     ; R13D = first sequence number
    mov r14d, [rbx + S_TX_TOTAL]    ; R14 = total length
    mov r12d, [rbx + S_TX_OFF]      ; R12 = offset of next byte to transmit

    ; Progress?
    mov eax, [rbx + S_SND_UNA]
    cmp eax, [rbx + S_TX_UNA]
    je .no_progress
    mov [rbx + S_TX_UNA], eax
    mov dword [rbx + S_TX_RETRY], 0
    mov dword [rbx + S_DUPACKS], 0
    call get_ticks
    mov [rbx + S_TX_TIMER], rax
.no_progress:
    mov r15d, [rbx + S_TX_UNA]
    sub r15d, r13d                  ; R15 = acknowledged bytes
    cmp r15, r14
    jae .complete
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
    mov [rbx + S_TX_TIMER], rax
.no_gap:
    call get_ticks
    sub rax, [rbx + S_TX_TIMER]
    cmp rax, TCP_RTO_MS
    jb .transmit_loop

    ; Timeout: go back to the first unacknowledged byte
    inc dword [rbx + S_TX_RETRY]
    cmp dword [rbx + S_TX_RETRY], TCP_MAX_RETRY
    ja .give_up
    call get_ticks
    mov [rbx + S_TX_TIMER], rax
    mov r12, r15
    cmp dword [rbx + S_SND_WND], 0
    jne .transmit_loop
    mov edi, 1                      ; zero window: probe with one byte
    call .segment
    mov eax, [rbx + S_SND_NXT]
    sub eax, r13d
    cmp rax, r15
    jne .save
    inc dword [rbx + S_SND_NXT]
    jmp .save

.transmit_loop:
    cmp r12, r14
    jae .save                       ; all sent, waiting for ACKs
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
    jle .save
    cmp rcx, rax
    jbe .transmit
    test r8, r8
    jnz .save
    mov rcx, rax
.transmit:
    mov rdi, rcx
    call .segment
    add r12, rdi
    lea eax, [r13d + r12d]
    mov ecx, eax
    sub ecx, [rbx + S_SND_NXT]
    jle .transmit_loop              ; retransmission: SND_NXT already past it
    mov [rbx + S_SND_NXT], eax
    jmp .transmit_loop

.save:
    mov [rbx + S_TX_OFF], r12d
    jmp .ret
.complete:
    mov byte [rbx + S_TX_STATE], TX_DONE
    jmp .ret
.give_up:
    lea rcx, [msg_tcp_timeout]
    call serial_puts
    mov byte [rbx + S_STATE], TCP_STATE_RESET
.fail:
    mov byte [rbx + S_TX_STATE], TX_FAILED
.ret:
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
; RBX = socket, R13D = first sequence number. Keeps RBX, RDI, R12-R15.
.segment:
    push rdi
    push rdi
    sub rsp, 1456
    mov rdx, rdi                    ; bytes left to gather
    lea rdi, [rsp + 20]
    mov r8d, r12d                   ; stream offset
    mov eax, [rbx + S_TX_HLEN]
    sub rax, r8
    jbe .from_body
    cmp rax, rdx
    cmova rax, rdx                  ; bytes taken from the header
    mov rsi, [rbx + S_TX_HDR]
    add rsi, r8
    mov rcx, rax
    rep movsb
    add r8, rax
    sub rdx, rax
.from_body:
    mov rsi, [rbx + S_TX_BODY]
    add rsi, r8
    mov eax, [rbx + S_TX_HLEN]
    sub rsi, rax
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

; Close connection. RCX = Socket ID. Anything still queued is abandoned.
tcp_close:
    push rbx
    call tcp_sock_ptr
    mov rbx, rax
    mov byte [rbx + S_TX_STATE], TX_IDLE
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

; Call regularly from the main loop: move queued data along and resend
; unacknowledged FINs
tcp_poll:
    push rbx
    push rsi
    push rdi
    lea rbx, [tcp_sockets]
    mov edi, MAX_SOCKETS
.next:
    cmp byte [rbx + S_TX_STATE], TX_BUSY
    jne .fin_check
    mov rcx, rbx
    call tcp_tx_pump
.fin_check:
    cmp byte [rbx + S_STATE], TCP_STATE_FIN_SENT
    jne .skip
    call get_ticks
    mov rsi, rax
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
    mov byte [rbx + S_TX_STATE], TX_IDLE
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
    jnz .rst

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
    ; A SYN with a new sequence number: either the peer forgot the old
    ; connection, or someone is forging packets. If the app owns the
    ; connection, answer with a challenge ACK (RFC 5961): a real peer that
    ; restarted replies with an exact-sequence RST, which ends it below.
    cmp byte [rbx + S_ACCEPTED], 0
    jne .send_ack
    mov byte [rbx + S_STATE], TCP_STATE_CLOSED
    movzx ecx, word [rbx + S_LPORT]
    mov al, [rsi + 13]
    jmp .new_connection

.rst:
    ; RFC 5961: only an RST at exactly the expected sequence number ends the
    ; connection. One elsewhere in the window gets a challenge ACK, and one
    ; outside it is ignored, so a blind attacker cannot guess their way in.
    mov eax, r14d
    sub eax, [rbx + S_RCV_NXT]
    jz .peer_reset
    cmp eax, RXBUF_SIZE
    jb .send_ack
    jmp .done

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
msg_tcp_timeout db "TCP: peer stopped responding, dropping connection", 13, 10, 0

section .bss
alignb 16
tcp_sockets resb MAX_SOCKETS * SOCKET_SIZE
