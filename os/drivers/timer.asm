; ==============================================================================
; x86-24scope OS - PIT 1ms Timer Driver
; ==============================================================================
bits 64
default rel

section .text

global timer_init
global sleep_ms
global get_ticks

extern idt_register_handler
extern apic_send_eoi
extern con_puts
extern serial_puts

; PIT IO Ports
PIT_DATA_PORT    equ 0x40
PIT_COMMAND_PORT equ 0x43

; 1193182 Hz / 1000 Hz = 1193 divisor
PIT_DIVISOR      equ 1193

; TSC frequency assumed when CPUID does not report one (3 GHz).
; The TSC is used when the PIT is absent (e.g. Hyper-V Gen 2 has no 8254) or
; its clock is gated off, as firmware on recent laptops likes to do.
DEFAULT_TSC_PER_MS equ 3000000

; Ticks that must arrive before the PIT is trusted. One is not enough: if EOI
; does not work, exactly one arrives and sleep_ms would hang forever.
PIT_DETECT_TICKS equ 5

timer_init:
    push rbp
    mov rbp, rsp
    push rcx
    push rdx

    call tsc_calibrate

    ; 1. Register timer_handler for IRQ0 (vector 32)
    mov rcx, 32                     ; IRQ0 -> Vector 32
    lea rdx, [timer_handler]
    call idt_register_handler

    ; 2. Configure 8254 PIT Channel 0
    ; Command: 0x36 = Channel 0, LSB/MSB access, Mode 3 (Square Wave), Binary
    mov dx, PIT_COMMAND_PORT
    mov al, 0x36
    out dx, al

    ; 3. Send Divisor LSB then MSB
    mov dx, PIT_DATA_PORT
    mov ax, PIT_DIVISOR
    out dx, al                      ; LSB
    mov al, ah
    out dx, al                      ; MSB

    ; 4. Detect whether PIT ticks actually arrive.
    ; Hyper-V Gen 2 and other modern platforms have no 8254; without this
    ; check sleep_ms would spin forever waiting for a tick.
    mov r8, [tick_count]
    add r8, PIT_DETECT_TICKS
    rdtsc
    shl rdx, 32
    or rax, rdx
    imul r9, [tsc_per_ms], 100      ; Wait up to ~100ms worth of cycles
    add r9, rax

.detect_loop:
    mov rax, [tick_count]
    cmp rax, r8
    jae .pit_ok
    pause
    rdtsc
    shl rdx, 32
    or rax, rdx
    cmp rax, r9
    jb .detect_loop

    ; No ticks observed: fall back to TSC-based delays
    mov byte [pit_present], 0
    lea rcx, [msg_timer_tsc]
    call con_puts
    lea rcx, [msg_timer_tsc]
    call serial_puts
    jmp .done

.pit_ok:
    mov byte [pit_present], 1
    lea rcx, [msg_timer_init]
    call con_puts
    lea rcx, [msg_timer_init]
    call serial_puts

.done:
    pop rdx
    pop rcx
    pop rbp
    ret

; Timer Interrupt Handler
align 8
timer_handler:
    push rax
    
    ; Increment global tick count
    lock inc qword [tick_count]

    ; Send EOI to APIC
    call apic_send_eoi

    pop rax
    ret

; Busy-wait for a given number of milliseconds
sleep_ms:
    ; RCX = Milliseconds to wait
    push rbx
    push rcx
    push rdx

    cmp byte [pit_present], 0
    je .tsc_wait

    mov rbx, [tick_count]
    add rbx, rcx                    ; Target tick = current + wait

.wait_loop:
    mov rax, [tick_count]
    cmp rax, rbx
    jb .wait_loop
    jmp .done

.tsc_wait:
    ; No PIT: burn cycles on the TSC
    imul rcx, [tsc_per_ms]
    rdtsc
    shl rdx, 32
    or rax, rdx
    add rcx, rax                    ; Target TSC value

.tsc_loop:
    pause
    rdtsc
    shl rdx, 32
    or rax, rdx
    cmp rax, rcx
    jb .tsc_loop

.done:
    pop rdx
    pop rcx
    pop rbx
    ret

; RAX = milliseconds since boot. Keeps all other registers.
get_ticks:
    cmp byte [pit_present], 0
    je .tsc
    mov rax, [tick_count]
    ret
.tsc:
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [tsc_base]
    xor edx, edx
    div qword [tsc_per_ms]
    pop rdx
    ret

; Record the TSC start value and its frequency, if CPUID knows it
tsc_calibrate:
    push rbx
    push rcx
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [tsc_base], rax

    xor eax, eax
    cpuid
    cmp eax, 0x15
    jb .done
    mov r8d, eax                    ; highest leaf

    ; Leaf 15h: crystal Hz (ECX) * EBX / EAX
    mov eax, 0x15
    xor ecx, ecx
    cpuid
    test eax, eax
    jz .base_clock
    test ebx, ebx
    jz .base_clock
    test ecx, ecx
    jz .base_clock
    mov r9d, eax
    mov eax, ecx
    mov ecx, ebx
    mul rcx
    div r9
    xor edx, edx
    mov ecx, 1000
    div rcx
    jmp .store

    ; Leaf 16h: base frequency in MHz
.base_clock:
    cmp r8d, 0x16
    jb .done
    mov eax, 0x16
    xor ecx, ecx
    cpuid
    movzx eax, ax
    imul eax, eax, 1000
.store:
    test rax, rax
    jz .done
    mov [tsc_per_ms], rax
.done:
    pop rdx
    pop rcx
    pop rbx
    ret

section .data
align 8
tick_count dq 0
tsc_base dq 0
tsc_per_ms dq DEFAULT_TSC_PER_MS
pit_present db 0

msg_timer_init db "Timer: PIT initialized for 1ms resolution.", 13, 10, 0
msg_timer_tsc  db "Timer: No PIT detected. Using TSC fallback for delays.", 13, 10, 0
