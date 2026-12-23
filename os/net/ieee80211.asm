; ==============================================================================
; x86-24scope OS - 802.11 / Ethernet Frame Encapsulation & Dispatcher
; ==============================================================================
bits 64
default rel

section .text

global net_handle_packet
global eth_send_packet

extern wifi_send_packet
extern wifi_get_mac
extern wifi_is_loopback
extern arp_handle_packet
extern arp_cache_add
extern ip_handle_packet
extern dhcp_get_our_ip
extern dhcp_get_subnet_mask
extern con_puts
extern serial_puts

; Handle incoming raw frame from WiFi driver
; RCX = Packet buffer pointer
; RDX = Packet length
net_handle_packet:
    push rbp
    mov rbp, rsp
    push rsi
    push rdi
    push rcx
    push rdx

    mov rsi, rcx                    ; rsi = packet buffer
    mov rdi, rdx                    ; rdi = packet length

    ; Check if packet is too small to contain even an Ethernet header (14 bytes)
    cmp rdi, 14
    jb .done

    ; Drop frames meant for other machines. The e1000 runs in promiscuous
    ; mode (its address filter can be locked by the management engine), so
    ; filter here: only our own MAC and broadcast get through.
    call wifi_is_loopback
    test eax, eax
    jnz .addressed_to_us
    test byte [rsi], 1              ; group bit: broadcast or multicast
    jnz .group
    call net_our_mac
    mov ecx, [rsi]
    cmp ecx, [rax]
    jne .done
    mov cx, [rsi + 4]
    cmp cx, [rax + 4]
    jne .done
    jmp .addressed_to_us
.group:
    cmp dword [rsi], 0xFFFFFFFF
    jne .done                       ; multicast: nothing here uses it
    cmp word [rsi + 4], 0xFFFF
    jne .done
.addressed_to_us:

    ; Note: on AX211, raw WiFi data frames are converted to standard 802.3 Ethernet frames
    ; by the firmware/driver wrapper. So the packet we receive from wifi_recv_packet
    ; starts directly with a standard Ethernet header!
    ; Ethernet Header:
    ; Offset 0..5:   Dest MAC (6 bytes)
    ; Offset 6..11:  Src MAC (6 bytes)
    ; Offset 12..13: EtherType (2 bytes, big endian)

    movzx eax, word [rsi + 12]      ; Read EtherType
    xchg al, ah                     ; Convert from big endian to CPU endian (little)

    ; Dispatch based on EtherType
    cmp ax, 0x0806                  ; ARP
    je .handle_arp
    cmp ax, 0x0800                  ; IPv4
    je .handle_ip
    jmp .done                       ; Ignore other protocols

.handle_arp:
    ; arp_handle_packet(rsi + 14, rdi - 14, rsi + 6)
    ; Pass packet payload, length, and source MAC address
    lea rcx, [rsi + 14]
    mov rdx, rdi
    sub rdx, 14
    lea r8, [rsi + 6]               ; Src MAC
    call arp_handle_packet
    jmp .done

.handle_ip:
    ; Learn Ethernet src MAC <-> IPv4 src for replies (avoids ARP race)
    cmp rdi, 14+20
    jb .ip_dispatch
    ; ...but only from neighbours talking to us: broadcast chatter would evict
    ; useful entries, and routed packets carry the router's MAC
    call dhcp_get_our_ip
    test eax, eax
    jz .ip_dispatch
    cmp eax, [rsi + 14 + 16]        ; IP dst
    jne .ip_dispatch
    mov ecx, eax
    xor ecx, [rsi + 14 + 12]
    call dhcp_get_subnet_mask
    test ecx, eax
    jnz .ip_dispatch
    lea rcx, [rsi + 6]              ; Eth src MAC
    mov edx, [rsi + 14 + 12]        ; IP src (offset 12 in IPv4 header)
    call arp_cache_add
.ip_dispatch:
    lea rcx, [rsi + 14]
    mov rdx, rdi
    sub rdx, 14
    call ip_handle_packet

.done:
    pop rdx
    pop rcx
    pop rdi
    pop rsi
    pop rbp
    ret

; RAX = pointer to our MAC address, read from the driver once and cached
net_our_mac:
    cmp byte [our_mac_valid], 0
    jne .have
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    lea rcx, [our_mac]
    call wifi_get_mac
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    mov byte [our_mac_valid], 1
.have:
    lea rax, [our_mac]
    ret

; Send a standard Ethernet frame
; RCX = Destination MAC address (6 bytes)
; RDX = EtherType (2 bytes, little endian)
; R8  = Payload pointer
; R9  = Payload length
eth_send_packet:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    sub rsp, 2048                   ; Temporary buffer to build Ethernet frame

    mov r12, r8                     ; Payload
    mov r13, r9                     ; Payload length

    ; 1. Build Ethernet Header
    lea rdi, [rsp + 0]              ; Frame start
    
    ; Dest MAC (6 bytes)
    mov rsi, rcx
    mov rcx, 6
    rep movsb

    ; Src MAC (6 bytes)
    mov rbx, rdi                    ; Save position to write Src MAC
    lea rcx, [rbx]
    call wifi_get_mac               ; Write our MAC directly into header
    add rdi, 6                      ; Advance past Src MAC

    ; EtherType (2 bytes, convert to big endian)
    mov eax, edx
    xchg al, ah
    mov [rdi], ax
    add rdi, 2                      ; Header finished (14 bytes total)

    ; 2. Copy Payload
    mov rsi, r12
    mov rcx, r13
    rep movsb

    ; Calculate total frame size
    mov rdx, r13
    add rdx, 14                     ; Header + Payload

    ; 3. Send via WiFi driver
    lea rcx, [rsp + 0]              ; Buffer
    ; rdx = total size
    call wifi_send_packet

    add rsp, 2048
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret

section .data
our_mac_valid db 0
our_mac times 6 db 0
