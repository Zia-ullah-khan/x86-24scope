; ==============================================================================
; x86-24scope OS - APIC and I/O APIC Interrupt Controller Driver
; ==============================================================================
bits 64
default rel

section .text

global apic_init
global apic_send_eoi
global ioapic_map_irq
global ioapic_base_ptr

extern irq0_pin_override
extern con_puts
extern serial_puts

; Legacy PIC Ports
PIC1_COMMAND equ 0x20
PIC1_DATA    equ 0x21
PIC2_COMMAND equ 0xA0
PIC2_DATA    equ 0xA1

; APIC Register Offsets
LAPIC_ID     equ 0x20
LAPIC_VER    equ 0x30
LAPIC_TPR    equ 0x80
LAPIC_EOI    equ 0xB0
LAPIC_SVR    equ 0xF0

; Default Physical Bases
DEFAULT_LAPIC_BASE  equ 0xFEE00000
DEFAULT_IOAPIC_BASE equ 0xFEC00000

; IOAPIC Register Indices
IOAPIC_ID    equ 0x00
IOAPIC_VER   equ 0x01
IOAPIC_ARB   equ 0x02
IOAPIC_REDTBL_BASE equ 0x10         ; Redirection table starts at index 0x10 (each entry is 2 dwords)

apic_init:
    push rbp
    mov rbp, rsp
    push rax
    push rbx
    push rcx
    push rdx

    ; 1. Disable legacy 8259 PIC
    mov al, 0xFF
    out PIC1_DATA, al
    out PIC2_DATA, al
    
    ; 2. Initialize Local APIC
    ; Read IA32_APIC_BASE MSR (0x1B)
    mov ecx, 0x1B
    rdmsr
    
    ; Base address is in EAX (bits 12..31) and EDX (bits 32..35)
    ; Bit 10: firmware left the APIC in x2APIC mode, where the registers are
    ; MSRs and the memory window is dead
    test eax, 0x400
    setnz [x2apic_mode]
    and eax, 0xFFFFF000             ; Mask off flags
    mov [lapic_base_ptr], rax       ; Save base address

    ; Enable APIC by setting bit 11 of MSR 0x1B
    rdmsr
    or eax, 0x800                   ; Set bit 11 (APIC Global Enable)
    wrmsr

    ; Set Spurious Interrupt Vector Register (SVR)
    ; Bit 8 must be set to 1 to enable the Local APIC software-wise.
    ; We map spurious interrupt to vector 0xFF.
    mov ecx, LAPIC_SVR
    call lapic_read
    or eax, 0x1FF                   ; Set bit 8 (APIC Software Enable) and Vector = 0xFF
    call lapic_write

    ; Set Task Priority Register (TPR) to 0 (allow all interrupts)
    mov ecx, LAPIC_TPR
    xor eax, eax
    call lapic_write

    ; 3. I/O APIC base: keep what ACPI reported, else the usual address
    cmp qword [ioapic_base_ptr], 0
    jne .have_ioapic
    mov eax, DEFAULT_IOAPIC_BASE
    mov [ioapic_base_ptr], rax
.have_ioapic:

    ; 4. Route IRQ0 (PIT) through I/O APIC to Vector 32, on the pin ACPI
    ; reported (2 unless overridden)
    mov ecx, [irq0_pin_override]
    mov edx, 32                     ; Vector 32 (IRQ0)
    call ioapic_map_irq

    ; Print status
    lea rcx, [msg_apic_init]
    call con_puts
    lea rcx, [msg_apic_init]
    call serial_puts

    ; 5. Enable hardware interrupts!
    sti

    pop rdx
    pop rcx
    pop rbx
    pop rax
    pop rbp
    ret

apic_send_eoi:
    push rax
    push rcx
    cmp qword [lapic_base_ptr], 0
    je .done
    mov ecx, LAPIC_EOI
    xor eax, eax
    call lapic_write                ; Write 0 to EOI register
.done:
    pop rcx
    pop rax
    ret

; ECX = register offset -> EAX. Keeps the other registers.
lapic_read:
    push rcx
    push rdx
    cmp byte [x2apic_mode], 0
    jne .msr
    mov rdx, [lapic_base_ptr]
    mov eax, [rdx + rcx]
    jmp .done
.msr:
    shr ecx, 4
    add ecx, 0x800
    rdmsr
.done:
    pop rdx
    pop rcx
    ret

; ECX = register offset, EAX = value. Keeps all registers.
lapic_write:
    push rcx
    push rdx
    cmp byte [x2apic_mode], 0
    jne .msr
    mov rdx, [lapic_base_ptr]
    mov [rdx + rcx], eax
    jmp .done
.msr:
    shr ecx, 4
    add ecx, 0x800
    xor edx, edx
    wrmsr
.done:
    pop rdx
    pop rcx
    ret

; Map a hardware IRQ line to an interrupt vector on the boot CPU
; RCX = I/O APIC Redirection Entry Index (0..23)
; RDX = Vector Number (32..255)
ioapic_map_irq:
    push rbx
    push rdi
    push rsi

    mov rdi, [ioapic_base_ptr]
    test rdi, rdi
    jz .done

    ; Calculate register indices for Redirection Entry
    ; Index = 0x10 + Entry * 2 (low dword)
    ; Index + 1 = 0x11 + Entry * 2 (high dword)
    mov r8, rcx
    shl r8, 1
    add r8, IOAPIC_REDTBL_BASE      ; r8 = register index for low dword

    ; 1. Write high dword first, so the entry never goes live with a stale
    ; destination: the APIC ID of the CPU we run on (not always 0)
    push rcx
    mov ecx, LAPIC_ID
    call lapic_read
    pop rcx
    cmp byte [x2apic_mode], 0
    je .have_dest                   ; already in bits 24..31
    shl eax, 24
.have_dest:
    and eax, 0xFF000000
    lea r9d, [r8 + 1]
    mov [rdi + 0x00], r9d           ; IOREGSEL
    mov [rdi + 0x10], eax           ; IOWIN

    ; 2. Write low dword: Vector (8 bits) + delivery mode (000 = physical) + trigger mode (0 = edge)
    ; We set flags: Delivery Mode = 0x000, Destination Mode = 0 (Physical), Active High, Edge Triggered
    mov eax, edx                    ; Vector number
    and eax, 0xFF                   ; Force byte limit
    
    ; Write to IOREGSEL
    mov [rdi + 0x00], r8d
    ; Write to IOWIN
    mov [rdi + 0x10], eax

.done:
    pop rsi
    pop rdi
    pop rbx
    ret

section .data
align 8
lapic_base_ptr  dq 0
ioapic_base_ptr dq 0
x2apic_mode db 0

msg_apic_init db "APIC: Interrupt controllers configured. Hardware interrupts enabled.", 13, 10, 0
