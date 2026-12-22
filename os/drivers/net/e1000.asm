; ==============================================================================
; x86-24scope OS - Intel e1000 / e1000e Ethernet Driver
; 82540EM/82545EM (QEMU), 82574L, and PCH-integrated I217/I218/I219.
;
; Bring-up order matters on I219 and follows Intel's documented sequence:
;   flush descriptor rings ONLY if the chip reports a hang -> global reset ->
;   errata bits -> rings -> wait for link -> enable TX.
; The flush leaves an unterminated packet in the TX unit, so it must always be
; followed by a reset; otherwise every later packet is stuck behind it.
; ==============================================================================
bits 64
default rel

section .text

global e1000_driver_init
global e1000_driver_send
global e1000_driver_recv
global e1000_driver_get_mac
global e1000_is_qemu
global e1000_dump_stats

extern con_puts
extern serial_puts
extern con_put_hex
extern con_newline
extern serial_put_hex
extern sleep_ms
extern get_ticks
extern pmm_alloc_page
extern vmm_map_mmio
extern pci_read_config
extern pci_write_config

; MMIO register offsets
E1000_CTRL     equ 0x0000
E1000_STATUS   equ 0x0008
E1000_EERD     equ 0x0014
E1000_CTRL_EXT equ 0x0018
E1000_MDIC     equ 0x0020
E1000_ICR      equ 0x00C0
E1000_IMS      equ 0x00D0
E1000_IMC      equ 0x00D8
E1000_RCTL     equ 0x0100
E1000_TCTL     equ 0x0400
E1000_TIPG     equ 0x0410
E1000_KABGTXD  equ 0x3004
E1000_RDBAL    equ 0x2800
E1000_RDBAH    equ 0x2804
E1000_RDLEN    equ 0x2808
E1000_RDH      equ 0x2810
E1000_RDT      equ 0x2818
E1000_RXDCTL   equ 0x2828
E1000_TDBAL    equ 0x3800
E1000_TDBAH    equ 0x3804
E1000_TDLEN    equ 0x3808
E1000_TDH      equ 0x3810
E1000_TDT      equ 0x3818
E1000_TIDV     equ 0x3820
E1000_TXDCTL   equ 0x3828
E1000_TARC0    equ 0x3840
E1000_TXDCTL1  equ 0x3928
E1000_TARC1    equ 0x3940
E1000_GPRC     equ 0x4074
E1000_GPTC     equ 0x4080
E1000_RXCSUM   equ 0x5000
E1000_RFCTL    equ 0x5008
E1000_MTA      equ 0x5200
E1000_RAL0     equ 0x5400
E1000_RAH0     equ 0x5404
E1000_WUC      equ 0x5800
E1000_WUFC     equ 0x5808
E1000_FEXTNVM7 equ 0x00E4
E1000_FEXTNVM9 equ 0x5BB4
E1000_FEXTNVM11 equ 0x5BBC
E1000_EXTCNF_CTRL equ 0x0F00
E1000_PHY_CTRL equ 0x0F10
E1000_PBECCSTS equ 0x100C
E1000_IOSFPC   equ 0x0F28
E1000_FWSM     equ 0x5B54

; CTRL bits
CTRL_ASDE      equ 0x20
CTRL_SLU       equ 0x40
CTRL_GIO_MASTER_DISABLE equ 0x4
CTRL_RST       equ 0x04000000
CTRL_PHY_RST   equ 0x80000000
CTRL_MEHE      equ 0x80000

; CTRL_EXT
CTRL_EXT_FORCE_SMBUS equ 0x800
CTRL_EXT_RO_DIS      equ 0x20000
CTRL_EXT_DRV_LOAD    equ 0x10000000
ICH_FWSM_PCIM2PCI    equ 0x01000000
ICH_FWSM_PCIM2PCI_COUNT equ 2000
KABGTXD_BGSQLBIAS    equ 0x00050000
PCI_CAP_PTR          equ 0x34
PCI_EXP_CAP_ID       equ 0x10
PCI_EXP_LNKCTL_ASPMC equ 0x3          ; ASPM L0s|L1 in Link Control

; STATUS bits
STATUS_LU            equ 0x2
STATUS_LAN_INIT_DONE equ 0x200
STATUS_PHYRA         equ 0x400

; EXTCNF_CTRL
EXTCNF_SWFLAG        equ 0x20

; FEXTNVM3

; PHY_CTRL (MAC CSR) — clear LPLU / gig disable for link
PHY_CTRL_D0A_LPLU        equ 0x2
PHY_CTRL_NOND0A_LPLU     equ 0x4
PHY_CTRL_NOND0A_GBE_DIS  equ 0x8
PHY_CTRL_GBE_DISABLE     equ 0x40

; RFCTL / MANC / SWSM
RFCTL_NFSW_DIS           equ 0x40
RFCTL_NFSR_DIS           equ 0x80
FEXTNVM7_SIDE_CLK_UNGATE equ 0x4
FEXTNVM9_CLKGATE_DIS     equ 0x800
FEXTNVM9_CLKREQ_DIS      equ 0x1000
FEXTNVM11_DISABLE_MULR   equ 0x2000
PBECCSTS_ECC_ENABLE      equ 0x10000
PCICFG_DESC_RING_STATUS  equ 0xE4
FLUSH_DESC_REQUIRED      equ 0x100
TCTL_RTLC                equ 0x01000000

; MDIC / PHY
MDIC_REG_SHIFT equ 16
MDIC_PHY_SHIFT equ 21
MDIC_OP_WRITE  equ 0x04000000
MDIC_OP_READ   equ 0x08000000
MDIC_READY     equ 0x10000000
MDIC_ERROR     equ 0x40000000
PHY_ADDR       equ 1
PHY_BMCR       equ 0
PHY_PAGE_SELECT equ 31
IGP_PAGE_SHIFT equ 5
BMCR_ANENABLE  equ 0x1000
BMCR_ANRESTART equ 0x0200
HV_OEM_PAGE    equ 768
HV_OEM_REG     equ 25
HV_OEM_LPLU    equ 0x0004
HV_OEM_GBE_DIS equ 0x0040
HV_OEM_RESTART_AN equ 0x0400
ICH_FWSM_FW_VALID equ 0x8000

; RCTL bits
RCTL_EN        equ 0x00000002
RCTL_SBP       equ 0x00000004
RCTL_UPE       equ 0x00000008
RCTL_MPE       equ 0x00000010
RCTL_LBM_NONE  equ 0x00000000
RCTL_RDMTS_HALF equ 0x00000000
RCTL_BAM       equ 0x00008000
RCTL_BSIZE_2048 equ 0x00000000
RCTL_SECRC     equ 0x04000000

; TCTL bits
TCTL_EN        equ 0x00000002
TCTL_PSP       equ 0x00000008
TCTL_CT_SHIFT  equ 4
TCTL_COLD_SHIFT equ 12

NUM_RX_DESC    equ 32
NUM_TX_DESC    equ 32
TX_STALL_MS    equ 100
RX_BUF_SIZE    equ 2048

; Bits used by the bring-up sequence
E1000_PBA                equ 0x1000
E1000_GCR                equ 0x5B00
E1000_FFLT_DBG           equ 0x5F04
CTRL_FRCSPD              equ 0x800
CTRL_FRCDPX              equ 0x1000
CTRL_EXT_PHYPDEN         equ 0x00100000
STATUS_FD                equ 0x1
STATUS_SPEED_1000        equ 0x80
STATUS_GIO_MASTER_ENABLE equ 0x00080000
ICH_FWSM_RSPCIPHY        equ 0x40     ; firmware permits PHY reset
GCR_NO_SNOOP_ALL         equ 0x3F
RFCTL_EXTEN              equ 0x8000
TARC0_MULTIQ_MASK        equ 0x30000000
TARC0_MULTIQ_2           equ 0x20000000
IOSFPC_RDMTS_HEX         equ 0x00010000
FFLT_DBG_DONT_GATE_DMA_CLK equ 0x1000
TIPG_DEFAULT             equ 0x00602008
TXDCTL_VALUE             equ 0x0141001F ; GRAN | bit22 | WTHRESH=1 | PTHRESH=31
TXD_CMD_EOP              equ 0x01
TXD_CMD_IFCS             equ 0x02

; Chip families, oldest to newest (compared with jb/jae)
CLASS_PCI                equ 0        ; 82540/82545
CLASS_82574              equ 1
CLASS_PCH                equ 2        ; ICH9 / 82579 / I217 / I218
CLASS_SPT                equ 3        ; I219, Skylake/Kaby Lake
CLASS_CNP                equ 4        ; I219, Cannon/Ice/Comet Lake
CLASS_TGP                equ 5        ; I219, Tiger Lake and newer

; Print a message to console and serial
%macro SAY 1
    lea rcx, [%1]
    call con_puts
    lea rcx, [%1]
    call serial_puts
%endmacro

; RCX = BAR physical, EDX = BDF
; Returns RAX = 1 on success, 0 on failure
e1000_driver_init:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12

    mov [e1000_mmio], rcx
    mov [e1000_bdf], edx
    mov byte [e1000_tx_on], 0

    ; Read PCI ID (vendor:device)
    call e1000_unpack_bdf
    xor r9d, r9d
    call pci_read_config
    shr eax, 16
    mov [e1000_device_id], ax
    call e1000_classify

    SAY msg_e1000_init
    lea rcx, [msg_e1000_devid]
    movzx edx, word [e1000_device_id]
    call e1000_say_hex

    mov rbx, [e1000_mmio]
    test rbx, rbx
    jz .fail

    ; Map BAR for metal (BARs may sit above the 4GB identity map)
    mov rcx, rbx
    mov rdx, 0x200000
    call vmm_map_mmio
    test rax, rax
    jz .fail

    call e1000_pci_set_master
    cmp byte [e1000_class], CLASS_PCH
    jb .no_aspm
    call e1000_pci_disable_aspm
.no_aspm:

    ; Read MAC before the reset clears RAL/RAH
    call e1000_read_mac
    call e1000_alloc_rings
    test rax, rax
    jz .fail

    lea rcx, [msg_e1000_mac]
    mov edx, dword [e1000_mac]
    bswap edx
    shl rdx, 16
    movzx eax, word [e1000_mac + 4]
    xchg al, ah
    or rdx, rax
    call e1000_say_hex

    xor ecx, ecx                    ; MAC-only reset first: least disruptive
    call e1000_hw_start
    call e1000_wait_link
    test eax, eax
    jnz .link_up

    ; No link. If the firmware allows it, reset MAC and PHY together and retry.
    cmp byte [e1000_class], CLASS_PCH
    jb .no_link
    test dword [rbx + E1000_FWSM], ICH_FWSM_RSPCIPHY
    jz .no_link
    SAY msg_e1000_phyrst
    mov ecx, CTRL_PHY_RST
    call e1000_hw_start
    call e1000_wait_link
    test eax, eax
    jnz .link_up

.no_link:
    ; Not fatal: e1000_driver_send enables TX as soon as a cable is plugged in.
    SAY msg_e1000_nolink
    lea rcx, [msg_e1000_status]
    mov edx, [rbx + E1000_STATUS]
    call e1000_say_hex
    mov rax, 1
    jmp .done

.link_up:
    call e1000_tx_start
    SAY msg_e1000_ok
    mov rax, 1
    jmp .done

.fail:
    SAY msg_e1000_fail
    xor rax, rax
.done:
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret

; Print message RCX followed by hex value RDX and a newline, console + serial
e1000_say_hex:
    push rsi
    push rdi
    mov rsi, rcx
    mov rdi, rdx
    call con_puts
    mov rcx, rdi
    call con_put_hex
    call con_newline
    mov rcx, rsi
    call serial_puts
    mov rcx, rdi
    call serial_put_hex
    lea rcx, [msg_e1000_crlf]
    call serial_puts
    pop rdi
    pop rsi
    ret

; Pick the chip family from e1000_device_id
e1000_classify:
    push rsi
    mov ax, [e1000_device_id]
    lea rsi, [e1000_class_table]
.next:
    cmp word [rsi], 0
    je .unlisted
    cmp ax, [rsi]
    je .hit
    add rsi, 4
    jmp .next
.unlisted:
    mov byte [e1000_class], CLASS_TGP   ; newest I219 parts
    pop rsi
    ret
.hit:
    mov al, [rsi + 2]
    mov [e1000_class], al
    pop rsi
    ret

; Full hardware bring-up up to (not including) TX enable. Also used to recover
; from a stalled transmitter. ECX = extra CTRL bits to assert with the reset.
; RBX = mmio
e1000_hw_start:
    push r12
    mov r12d, ecx
    mov byte [e1000_tx_on], 0

    cmp byte [e1000_class], CLASS_SPT
    jb .no_flush
    call e1000_flush_if_hung
.no_flush:
    mov ecx, r12d
    call e1000_reset
    call e1000_init_hw_bits
    call e1000_program_rx
    call e1000_program_tx

    ; Set link up; let the PHY choose speed and duplex
    mov eax, [rbx + E1000_CTRL]
    and eax, ~(CTRL_PHY_RST | CTRL_GIO_MASTER_DISABLE | CTRL_FRCSPD | CTRL_FRCDPX)
    or eax, CTRL_SLU
    cmp byte [e1000_class], CLASS_PCH
    jae .no_asde
    or eax, CTRL_ASDE
.no_asde:
    call e1000_ew32_ctrl
    cmp byte [e1000_class], CLASS_PCH
    jb .done
    call e1000_phy_start
.done:
    pop r12
    ret

; I219: if the chip reports unfinished descriptors, drain them so the reset
; does not wedge the DMA unit. MUST be followed by e1000_reset.
e1000_flush_if_hung:
    mov eax, [rbx + E1000_FEXTNVM11]
    or eax, FEXTNVM11_DISABLE_MULR
    mov ecx, E1000_FEXTNVM11
    call e1000_ew32

    cmp dword [rbx + E1000_TDLEN], 0
    je .done
    call e1000_hang_state
    test eax, FLUSH_DESC_REQUIRED
    jz .done
    SAY msg_e1000_hang

    ; One descriptor pointing at the ring itself, no EOP
    mov eax, [rbx + E1000_TCTL]
    and eax, ~TCTL_EN
    mov ecx, E1000_TCTL
    call e1000_ew32
    call e1000_program_tx_ring
    mov rax, [tx_ring_phys]
    mov [rax], rax
    mov dword [rax + 8], 512 | (TXD_CMD_IFCS << 24)
    mov dword [rax + 12], 0
    mov eax, [rbx + E1000_TCTL]
    or eax, TCTL_EN
    mov ecx, E1000_TCTL
    call e1000_ew32
    mov eax, 1
    mov ecx, E1000_TDT
    call e1000_ew32
    mov rcx, 2
    call sleep_ms

    ; Still flagged: the RX ring is the culprit
    call e1000_hang_state
    test eax, FLUSH_DESC_REQUIRED
    jz .done
    mov eax, [rbx + E1000_RCTL]
    and eax, ~RCTL_EN
    mov ecx, E1000_RCTL
    call e1000_ew32
    mov rcx, 1
    call sleep_ms
    mov eax, [rbx + E1000_RXDCTL]
    and eax, 0xFFFFC000
    or eax, 0x1F | (1 << 8) | (1 << 24)
    mov ecx, E1000_RXDCTL
    call e1000_ew32
    mov eax, [rbx + E1000_RCTL]
    or eax, RCTL_EN
    mov ecx, E1000_RCTL
    call e1000_ew32
    mov rcx, 1
    call sleep_ms
    mov eax, [rbx + E1000_RCTL]
    and eax, ~RCTL_EN
    mov ecx, E1000_RCTL
    call e1000_ew32
.done:
    ret

; EAX = PCI descriptor ring status word
e1000_hang_state:
    call e1000_unpack_bdf
    mov r9d, PCICFG_DESC_RING_STATUS
    call pci_read_config
    ret

; Global reset. ECX = extra CTRL bits (0 or CTRL_PHY_RST). RBX = mmio
e1000_reset:
    push r12
    push r13
    mov r12d, ecx

    ; Quiesce: no interrupts, RX and TX off
    mov eax, 0xFFFFFFFF
    mov ecx, E1000_IMC
    call e1000_ew32
    xor eax, eax
    mov ecx, E1000_RCTL
    call e1000_ew32
    mov eax, TCTL_PSP
    mov ecx, E1000_TCTL
    call e1000_ew32
    mov eax, [rbx + E1000_STATUS]   ; flush posted writes

    ; PCIe parts: stop bus mastering and wait for outstanding requests
    cmp byte [e1000_class], CLASS_PCI
    je .quiet
    mov eax, [rbx + E1000_CTRL]
    or eax, CTRL_GIO_MASTER_DISABLE
    call e1000_ew32_ctrl
    mov r13d, 80
.wait_master:
    test dword [rbx + E1000_STATUS], STATUS_GIO_MASTER_ENABLE
    jz .quiet
    mov rcx, 1
    call sleep_ms
    dec r13d
    jnz .wait_master
.quiet:
    mov rcx, 10
    call sleep_ms

    cmp byte [e1000_class], CLASS_PCH
    jb .do_reset
    call e1000_acquire_swflag       ; released by the reset itself
.do_reset:
    mov eax, [rbx + E1000_CTRL]
    or eax, CTRL_RST
    or eax, r12d
    call e1000_ew32_ctrl
    ; No MMIO reads until the reset is over: they hang the bus on PCH parts
    mov rcx, 30
    call sleep_ms
    call e1000_pci_set_master

    cmp byte [e1000_class], CLASS_PCH
    jb .masked
    test r12d, CTRL_PHY_RST
    jz .phy_kept
    ; PHY was reset too: wait for the hardware to load its configuration
    mov rcx, 10
    call sleep_ms
    mov r13d, 150
.wait_cfg:
    test dword [rbx + E1000_STATUS], STATUS_LAN_INIT_DONE
    jnz .cfg_done
    mov rcx, 1
    call sleep_ms
    dec r13d
    jnz .wait_cfg
.cfg_done:
    mov eax, [rbx + E1000_STATUS]
    and eax, ~(STATUS_LAN_INIT_DONE | STATUS_PHYRA)
    mov ecx, E1000_STATUS
    call e1000_ew32
.phy_kept:
    call e1000_release_swflag
    mov eax, [rbx + E1000_KABGTXD]
    or eax, KABGTXD_BGSQLBIAS
    mov ecx, E1000_KABGTXD
    call e1000_ew32
.masked:
    mov eax, 0xFFFFFFFF
    mov ecx, E1000_IMC
    call e1000_ew32
    mov eax, [rbx + E1000_ICR]
    pop r13
    pop r12
    ret

; Ownership, errata bits, addresses and filters (after every reset)
e1000_init_hw_bits:
    push r12

    mov eax, [rbx + E1000_CTRL_EXT]
    cmp byte [e1000_class], CLASS_82574
    jb .filters
    or eax, CTRL_EXT_DRV_LOAD | CTRL_EXT_RO_DIS
    cmp byte [e1000_class], CLASS_PCH
    jb .ctrl_ext
    or eax, (1 << 22) | CTRL_EXT_PHYPDEN
    and eax, ~CTRL_EXT_FORCE_SMBUS
.ctrl_ext:
    mov ecx, E1000_CTRL_EXT
    call e1000_ew32
    ; Make DMA snoop the CPU caches
    mov eax, [rbx + E1000_GCR]
    and eax, ~GCR_NO_SNOOP_ALL
    mov ecx, E1000_GCR
    call e1000_ew32
    xor eax, eax
    mov ecx, E1000_WUC
    call e1000_ew32

    cmp byte [e1000_class], CLASS_PCH
    jb .filters

    ; Transmit arbitration errata bits
    mov eax, [rbx + E1000_TARC0]
    or eax, (1 << 23) | (1 << 24) | (1 << 26) | (1 << 27)
    cmp byte [e1000_class], CLASS_SPT
    jne .tarc0
    ; Skylake/Kaby Lake only: at most 2 outstanding TX requests
    and eax, ~TARC0_MULTIQ_MASK
    or eax, TARC0_MULTIQ_2
.tarc0:
    mov ecx, E1000_TARC0
    call e1000_ew32
    mov eax, [rbx + E1000_TARC1]
    or eax, (1 << 24) | (1 << 26) | (1 << 28) | (1 << 30)
    mov ecx, E1000_TARC1
    call e1000_ew32

    ; Legacy 16-byte RX descriptors, NFS filtering off
    mov eax, [rbx + E1000_RFCTL]
    or eax, RFCTL_NFSW_DIS | RFCTL_NFSR_DIS
    and eax, ~RFCTL_EXTEN
    mov ecx, E1000_RFCTL
    call e1000_ew32

    cmp byte [e1000_class], CLASS_SPT
    jb .filters
    mov eax, [rbx + E1000_PBECCSTS]
    or eax, PBECCSTS_ECC_ENABLE
    mov ecx, E1000_PBECCSTS
    call e1000_ew32
    mov eax, [rbx + E1000_CTRL]
    or eax, CTRL_MEHE
    call e1000_ew32_ctrl
    mov eax, 26                     ; 26 KB RX packet buffer, rest for TX
    mov ecx, E1000_PBA
    call e1000_ew32
    mov eax, [rbx + E1000_FEXTNVM7]
    or eax, FEXTNVM7_SIDE_CLK_UNGATE
    mov ecx, E1000_FEXTNVM7
    call e1000_ew32
    mov eax, [rbx + E1000_FEXTNVM9]
    or eax, FEXTNVM9_CLKGATE_DIS | FEXTNVM9_CLKREQ_DIS
    mov ecx, E1000_FEXTNVM9
    call e1000_ew32

    cmp byte [e1000_class], CLASS_SPT
    jne .not_spt
    mov eax, [rbx + E1000_IOSFPC]
    or eax, IOSFPC_RDMTS_HEX
    mov ecx, E1000_IOSFPC
    call e1000_ew32
.not_spt:
    cmp byte [e1000_class], CLASS_TGP
    jb .filters
    mov eax, [rbx + E1000_FFLT_DBG]
    or eax, FFLT_DBG_DONT_GATE_DMA_CLK
    mov ecx, E1000_FFLT_DBG
    call e1000_ew32

.filters:
    ; Station address
    mov eax, dword [e1000_mac]
    mov ecx, E1000_RAL0
    call e1000_ew32
    movzx eax, word [e1000_mac + 4]
    or eax, 0x80000000
    mov ecx, E1000_RAH0
    call e1000_ew32

    ; Multicast table: 32 entries on PCH, 128 elsewhere
    mov r12d, 128
    cmp byte [e1000_class], CLASS_PCH
    jb .clear_mta
    mov r12d, 32
.clear_mta:
    xor eax, eax
    lea ecx, [r12 * 4 + E1000_MTA - 4]
    call e1000_ew32
    dec r12d
    jnz .clear_mta

    xor eax, eax
    mov ecx, E1000_RXCSUM
    call e1000_ew32
    pop r12
    ret

; Clear low-power limits and restart auto-negotiation (PCH parts)
e1000_phy_start:
    mov eax, [rbx + E1000_PHY_CTRL]
    and eax, ~(PHY_CTRL_D0A_LPLU | PHY_CTRL_NOND0A_LPLU | PHY_CTRL_NOND0A_GBE_DIS | PHY_CTRL_GBE_DISABLE)
    mov ecx, E1000_PHY_CTRL
    call e1000_ew32

    call e1000_acquire_swflag
    test rax, rax
    jz .busy
    ; OEM bits: allow full speed
    mov ecx, (HV_OEM_PAGE << 16) | HV_OEM_REG
    mov edx, HV_OEM_LPLU | HV_OEM_GBE_DIS
    xor r8d, r8d
    call e1000_phy_modify
    ; BMCR (page 0): power up, enable + restart auto-negotiation
    mov ecx, PHY_BMCR
    mov edx, 0xFFFF
    mov r8d, BMCR_ANENABLE | BMCR_ANRESTART
    call e1000_phy_modify
    call e1000_release_swflag
    ret
.busy:
    SAY msg_e1000_phybusy
    ret

; PHY read-modify-write; caller holds SWFLAG.
; ECX = page << 16 | reg, EDX = bits to clear, R8D = bits to set. RAX = 1 ok
e1000_phy_modify:
    push r12
    push r13
    push r14
    mov r12d, ecx
    mov r13d, edx
    mov r14d, r8d

    mov edx, r12d
    shr edx, 16
    shl edx, IGP_PAGE_SHIFT
    mov ecx, PHY_PAGE_SELECT
    call e1000_mdic_write
    test eax, eax
    jz .out
    movzx ecx, r12w
    call e1000_mdic_read
    test eax, eax
    js .restore
    not r13d
    and eax, r13d
    or eax, r14d
    mov edx, eax
    movzx ecx, r12w
    call e1000_mdic_write
.restore:
    push rax
    xor edx, edx
    mov ecx, PHY_PAGE_SELECT
    call e1000_mdic_write
    pop rax
.out:
    pop r14
    pop r13
    pop r12
    ret

; ECX = PHY register. EAX = 16-bit value, or -1 on error
e1000_mdic_read:
    xor edx, edx
    mov eax, MDIC_OP_READ
    jmp e1000_mdic_op

; ECX = PHY register, EDX = 16-bit data. EAX = 1 ok, 0 error
e1000_mdic_write:
    mov eax, MDIC_OP_WRITE
    call e1000_mdic_op
    not eax
    shr eax, 31                     ; -1 -> 0, anything else -> 1
    ret

e1000_mdic_op:
    push r12
    and ecx, 0x1F
    shl ecx, MDIC_REG_SHIFT
    or eax, ecx
    or eax, PHY_ADDR << MDIC_PHY_SHIFT
    movzx edx, dx
    or eax, edx
    mov ecx, E1000_MDIC
    call e1000_ew32
    mov r12d, 100
.wait:
    mov eax, [rbx + E1000_MDIC]
    test eax, MDIC_READY
    jnz .ready
    mov rcx, 1
    call sleep_ms
    dec r12d
    jnz .wait
    jmp .err
.ready:
    test eax, MDIC_ERROR
    jnz .err
    movzx eax, ax
    pop r12
    ret
.err:
    mov eax, -1
    pop r12
    ret

; Wait up to 5 s for link. EAX = 1 if up
e1000_wait_link:
    push r12
    mov r12d, 250
.wait:
    test dword [rbx + E1000_STATUS], STATUS_LU
    jnz .up
    mov rcx, 20
    call sleep_ms
    dec r12d
    jnz .wait
    xor eax, eax
    pop r12
    ret
.up:
    mov eax, 1
    pop r12
    ret

; Link is up: apply speed-dependent settings, then enable the transmitter
e1000_tx_start:
    push r12
    cmp byte [e1000_class], CLASS_SPT
    jb .enable

    mov r12d, [rbx + E1000_STATUS]
    and r12d, STATUS_SPEED_1000
    mov eax, TIPG_DEFAULT
    test r12d, r12d
    jnz .tipg
    test dword [rbx + E1000_STATUS], STATUS_FD
    jz .tipg
    mov eax, TIPG_DEFAULT + 4       ; 10/100 full duplex: IPGT = 0xC
.tipg:
    mov ecx, E1000_TIPG
    call e1000_ew32

    call e1000_acquire_swflag
    test rax, rax
    jz .enable
    ; PLL clock gate and TX pointer gap (packet loss / stall errata)
    mov ecx, (772 << 16) | 28
    mov edx, 0x07FF
    mov r8d, 0x3E8
    test r12d, r12d
    jz .pll
    mov r8d, 0xFA
.pll:
    call e1000_phy_modify
    mov ecx, (776 << 16) | 20
    mov edx, 0xFFFF
    mov r8d, 0xC023
    test r12d, r12d
    jz .gap
    mov edx, 0x3FF << 2
    mov r8d, 0x18 << 2
.gap:
    call e1000_phy_modify
    test r12d, r12d
    jz .phy_done
    mov ecx, (770 << 16) | 17
    xor edx, edx
    mov r8d, 0x200                  ; K1 clock request
    call e1000_phy_modify
.phy_done:
    call e1000_release_swflag

.enable:
    mov eax, [rbx + E1000_TCTL]
    or eax, TCTL_EN
    mov ecx, E1000_TCTL
    call e1000_ew32
    mov byte [e1000_tx_on], 1
    pop r12
    ret

; One ring page each for RX/TX plus one page per descriptor buffer.
; RAX = 1 ok
e1000_alloc_rings:
    push rbx
    push rdi
    call pmm_alloc_page
    test rax, rax
    jz .fail
    mov [rx_ring_phys], rax
    call pmm_alloc_page
    test rax, rax
    jz .fail
    mov [tx_ring_phys], rax
    xor ebx, ebx
.bufs:
    call pmm_alloc_page
    test rax, rax
    jz .fail
    lea rdi, [rx_bufs]              ; tx_bufs follows rx_bufs
    mov [rdi + rbx * 8], rax
    inc ebx
    cmp ebx, NUM_RX_DESC + NUM_TX_DESC
    jb .bufs
    mov eax, 1
    jmp .done
.fail:
    xor eax, eax
.done:
    pop rdi
    pop rbx
    ret

e1000_program_rx:
    push rsi
    push rdi
    mov rdi, [rx_ring_phys]
    lea rsi, [rx_bufs]
    xor ecx, ecx
.fill:
    mov rax, [rsi + rcx * 8]
    mov [rdi], rax
    mov qword [rdi + 8], 0
    add rdi, 16
    inc ecx
    cmp ecx, NUM_RX_DESC
    jb .fill
    mov dword [rx_cur], 0

    mov rax, [rx_ring_phys]
    mov ecx, E1000_RDBAL
    call e1000_ew32
    shr rax, 32
    mov ecx, E1000_RDBAH
    call e1000_ew32
    mov eax, NUM_RX_DESC * 16
    mov ecx, E1000_RDLEN
    call e1000_ew32
    xor eax, eax
    mov ecx, E1000_RDH
    call e1000_ew32
    mov ecx, E1000_RDT
    call e1000_ew32
    ; UPE keeps us receiving even if the ME blocks the RAL/RAH writes
    mov eax, RCTL_EN | RCTL_UPE | RCTL_BAM | RCTL_BSIZE_2048 | RCTL_SECRC
    mov ecx, E1000_RCTL
    call e1000_ew32
    mov eax, NUM_RX_DESC - 1
    mov ecx, E1000_RDT
    call e1000_ew32
    pop rdi
    pop rsi
    ret

; Empty TX ring, head = tail = 0
e1000_program_tx_ring:
    push rdi
    mov rdi, [tx_ring_phys]
    mov ecx, NUM_TX_DESC * 2
    xor eax, eax
    rep stosq
    mov dword [tx_cur], 0
    mov rax, [tx_ring_phys]
    mov ecx, E1000_TDBAL
    call e1000_ew32
    shr rax, 32
    mov ecx, E1000_TDBAH
    call e1000_ew32
    mov eax, NUM_TX_DESC * 16
    mov ecx, E1000_TDLEN
    call e1000_ew32
    xor eax, eax
    mov ecx, E1000_TDH
    call e1000_ew32
    mov ecx, E1000_TDT
    call e1000_ew32
    pop rdi
    ret

; TX ring + transmit parameters; TCTL.EN stays off until link is up
e1000_program_tx:
    call e1000_program_tx_ring
    xor eax, eax
    mov ecx, E1000_TIDV
    call e1000_ew32
    mov eax, TIPG_DEFAULT
    mov ecx, E1000_TIPG
    call e1000_ew32
    mov eax, [rbx + E1000_TXDCTL]
    and eax, ~0x003F003F            ; WTHRESH, PTHRESH
    or eax, TXDCTL_VALUE
    mov ecx, E1000_TXDCTL
    call e1000_ew32
    cmp byte [e1000_class], CLASS_PCI
    je .one_queue
    mov ecx, E1000_TXDCTL1
    call e1000_ew32
.one_queue:
    mov eax, TCTL_PSP | TCTL_RTLC | (15 << TCTL_CT_SHIFT) | (63 << TCTL_COLD_SHIFT)
    mov ecx, E1000_TCTL
    call e1000_ew32
    ret

; Diagnostics, printed when DHCP fails
e1000_dump_stats:
    push rbx
    mov rbx, [e1000_mmio]
    test rbx, rbx
    jz .done
    lea rcx, [msg_e1000_status]
    mov edx, [rbx + E1000_STATUS]
    call e1000_say_hex
    lea rcx, [msg_e1000_tdh]
    mov edx, [rbx + E1000_TDH]
    call e1000_say_hex
    lea rcx, [msg_e1000_tdt]
    mov edx, [rbx + E1000_TDT]
    call e1000_say_hex
    lea rcx, [msg_e1000_tctl]
    mov edx, [rbx + E1000_TCTL]
    call e1000_say_hex
    lea rcx, [msg_e1000_fwsm]
    mov edx, [rbx + E1000_FWSM]
    call e1000_say_hex
    lea rcx, [msg_e1000_gptc]
    mov edx, [rbx + E1000_GPTC]
    call e1000_say_hex
    lea rcx, [msg_e1000_gprc]
    mov edx, [rbx + E1000_GPRC]
    call e1000_say_hex
.done:
    pop rbx
    ret

; RCX = packet, RDX = length
e1000_driver_send:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14

    mov rsi, rcx
    mov r12, rdx
    mov rbx, [e1000_mmio]
    test rbx, rbx
    jz .done
    test r12, r12
    jz .done
    cmp r12, 1514
    ja .done                        ; never put a truncated frame on the wire

    cmp byte [e1000_tx_on], 0
    jne .tx_ready
    ; Booted without a cable: start TX once link appears
    test dword [rbx + E1000_STATUS], STATUS_LU
    jz .done
    push rsi
    SAY msg_e1000_ok
    call e1000_tx_start
    pop rsi
.tx_ready:

    ; Frames are queued without waiting for the wire. Watch the hardware's
    ; head pointer instead: frames pending and no movement means a stall.
    mov r14d, TX_STALL_MS           ; naps allowed while the ring is full
.check_ring:
    call get_ticks
    mov ecx, [rbx + E1000_TDH]
    cmp ecx, [tx_cur]
    je .progress                    ; everything sent
    cmp ecx, [tx_last_head]
    jne .progress
    sub rax, [tx_progress_tick]
    cmp rax, TX_STALL_MS
    ja .stalled
    jmp .check_room
.progress:
    mov [tx_last_head], ecx
    mov [tx_progress_tick], rax
.check_room:
    mov eax, [tx_cur]
    sub eax, ecx
    and eax, NUM_TX_DESC - 1        ; frames pending
    cmp eax, NUM_TX_DESC - 2
    jb .have_room
    dec r14d
    jz .stalled
    mov rcx, 1
    call sleep_ms
    jmp .check_ring
.have_room:

    ; Each descriptor owns its buffer, so a frame still being fetched is safe
    mov r13d, [tx_cur]
    lea rax, [tx_bufs]
    mov rdi, [rax + r13 * 8]
    mov r14, rdi
    mov rcx, r12
    rep movsb
    cmp r12d, 60                    ; pad to the Ethernet minimum
    jae .sized
    mov ecx, 60
    sub ecx, r12d
    xor eax, eax
    rep stosb
    mov r12d, 60
.sized:
    mov rdi, r13
    shl rdi, 4
    add rdi, [tx_ring_phys]
    mov [rdi], r14
    mov dword [rdi + 12], 0
    mov eax, r12d
    or eax, (TXD_CMD_EOP | TXD_CMD_IFCS) << 24
    mov [rdi + 8], eax
    sfence

    inc r13d
    and r13d, NUM_TX_DESC - 1
    mov [tx_cur], r13d

    ; The ME can swallow this write: confirm it and retry
    mov r14d, 10
.write_tail:
    mov eax, r13d
    mov ecx, E1000_TDT
    call e1000_ew32
    cmp [rbx + E1000_TDT], r13d
    je .tail_ok
    dec r14d
    jnz .write_tail
.tail_ok:

    jmp .done

.stalled:
    ; Stalled. If the cable was pulled just wait for link, otherwise report
    ; and rebuild the transmitter from reset.
    test dword [rbx + E1000_STATUS], STATUS_LU
    jz .restart
    SAY msg_e1000_txfail
    call e1000_dump_stats
.restart:
    xor ecx, ecx
    call e1000_hw_start             ; this frame is lost; TCP and DHCP resend

.done:
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret

; RCX = dest buffer (2048 bytes) -> RAX = length, 0 if nothing usable
e1000_driver_recv:
    push rbx
    push rsi
    push rdi

    mov r9, rcx
    mov ebx, [rx_cur]
    mov rdx, rbx
    shl rdx, 4
    add rdx, [rx_ring_phys]         ; RDX = descriptor
    xor eax, eax
    mov r8d, [rdx + 12]             ; status, errors
    test r8b, 0x01                  ; DD
    jz .done

    test r8b, 0x02                  ; must be a whole frame (EOP)...
    jz .recycle
    test r8d, 0x9700                ; ...without CRC/symbol/sequence/carrier/RX errors
    jnz .recycle
    movzx eax, word [rdx + 8]
    cmp eax, 1518
    ja .oversize
    lea rsi, [rx_bufs]
    mov rsi, [rsi + rbx * 8]
    mov rdi, r9
    mov ecx, eax
    rep movsb
    jmp .recycle
.oversize:
    xor eax, eax

.recycle:
    mov qword [rdx + 8], 0
    push rax
    mov ecx, ebx
    inc ebx
    and ebx, NUM_RX_DESC - 1
    mov [rx_cur], ebx
    mov rbx, [e1000_mmio]
    mov eax, ecx
    mov ecx, E1000_RDT
    call e1000_ew32
    pop rax
.done:
    pop rdi
    pop rsi
    pop rbx
    ret

; Wait if ME is accessing MAC CSR (FWSM.PCIM2PCI)
e1000_mmio_wait_me:
    push rax
    push rcx
    mov ecx, ICH_FWSM_PCIM2PCI_COUNT
.wait:
    mov eax, [rbx + E1000_FWSM]
    test eax, ICH_FWSM_PCIM2PCI
    jz .ok
    pause
    dec ecx
    jnz .wait
.ok:
    pop rcx
    pop rax
    ret

; ECX = register offset, EAX = value, RBX = mmio
e1000_ew32:
    push rax
    call e1000_mmio_wait_me
    pop rax
    mov [rbx + rcx], eax
    ret

; EAX = CTRL value
e1000_ew32_ctrl:
    push rcx
    mov ecx, E1000_CTRL
    call e1000_ew32
    pop rcx
    ret

; Re-enable PCI Memory Space + Bus Master for e1000_bdf (preserves all regs except rax)
e1000_pci_set_master:
    push rbx
    push rcx
    push rdx
    push r8
    push r9

    mov eax, [e1000_bdf]
    movzx r8d, al                   ; function
    mov ecx, eax
    shr ecx, 8
    movzx edx, cl                   ; device
    shr eax, 16
    movzx ecx, al                   ; bus
    mov r9, 0x04
    push rcx
    push rdx
    push r8
    call pci_read_config
    pop r8
    pop rdx
    pop rcx
    or eax, 0x06                    ; Memory Space | Bus Master
    mov r9, 0x04
    push rax
    sub rsp, 32
    call pci_write_config
    add rsp, 40

    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rbx
    ret

; Unpack e1000_bdf → RCX=bus, RDX=dev, R8=func
e1000_unpack_bdf:
    mov eax, [e1000_bdf]
    movzx r8d, al
    mov ecx, eax
    shr ecx, 8
    movzx edx, cl
    shr eax, 16
    movzx ecx, al
    ret

; Find PCI capability ID in AL. Returns R9=cap offset, CF=1 if missing.
e1000_pci_find_cap:
    push rax
    push rbx
    mov bl, al                      ; wanted ID
    call e1000_unpack_bdf
    mov r9, PCI_CAP_PTR
    push rcx
    push rdx
    push r8
    call pci_read_config
    pop r8
    pop rdx
    pop rcx
    movzx eax, al
.walk:
    and eax, 0xFC
    jz .miss
    mov r9, rax
    push rax
    push rcx
    push rdx
    push r8
    call pci_read_config
    pop r8
    pop rdx
    pop rcx
    pop r9
    cmp al, bl
    je .hit
    movzx eax, ah
    jmp .walk
.hit:
    pop rbx
    pop rax
    clc
    ret
.miss:
    pop rbx
    pop rax
    stc
    ret

; Disable ASPM on I219 — known to stall TX DMA on some PCH parts
e1000_pci_disable_aspm:
    push rax
    push rcx
    push rdx
    push r8
    push r9
    mov al, PCI_EXP_CAP_ID
    call e1000_pci_find_cap
    jc .done
    ; Link Control is at PCIe cap + 0x10
    lea r9, [r9 + 0x10]
    and r9, 0xFC
    call e1000_unpack_bdf
    push rcx
    push rdx
    push r8
    push r9
    call pci_read_config
    pop r9
    pop r8
    pop rdx
    pop rcx
    and eax, ~PCI_EXP_LNKCTL_ASPMC
    push rax
    sub rsp, 32
    call pci_write_config
    add rsp, 40
.done:
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rax
    ret

; RAX = 1 if SWFLAG acquired
e1000_acquire_swflag:
    push rcx
    push rdx
    mov ecx, 100
.swflag_try:
    mov eax, [rbx + E1000_EXTCNF_CTRL]
    test eax, EXTCNF_SWFLAG
    jnz .swflag_wait
    or eax, EXTCNF_SWFLAG
    mov [rbx + E1000_EXTCNF_CTRL], eax
    mov eax, [rbx + E1000_EXTCNF_CTRL]
    test eax, EXTCNF_SWFLAG
    jnz .swflag_ok
.swflag_wait:
    push rcx
    mov rcx, 10
    call sleep_ms
    pop rcx
    loop .swflag_try
    xor eax, eax
    pop rdx
    pop rcx
    ret
.swflag_ok:
    mov eax, 1
    pop rdx
    pop rcx
    ret

e1000_release_swflag:
    push rax
    mov eax, [rbx + E1000_EXTCNF_CTRL]
    and eax, ~EXTCNF_SWFLAG
    mov [rbx + E1000_EXTCNF_CTRL], eax
    pop rax
    ret

e1000_read_mac:
    push rbx
    push rsi
    mov rbx, [e1000_mmio]

    ; Prefer RAL first (UEFI often left a valid MAC; EEPROM/EERD varies by chip)
    mov eax, [rbx + E1000_RAL0]
    mov edx, [rbx + E1000_RAH0]
    mov [e1000_mac], eax
    mov [e1000_mac + 4], dx
    mov eax, dword [e1000_mac]
    or eax, dword [e1000_mac + 2]
    test eax, eax
    jnz .mac_ok

    ; Fallback: legacy EERD (82540/QEMU). ICH/I219 uses different DONE bit.
    xor esi, esi
.eeprom_loop:
    mov eax, esi
    shl eax, 2
    or eax, 0x00000001
    mov [rbx + E1000_EERD], eax
    mov ecx, 1000
.wait_eerd:
    mov eax, [rbx + E1000_EERD]
    test eax, 0x02                  ; ICH DONE
    jnz .eerd_done
    test eax, 0x10                  ; legacy DONE
    jnz .eerd_done
    loop .wait_eerd
    jmp .mac_ok                     ; leave zeros / whatever we have
.eerd_done:
    shr eax, 16
    mov [e1000_mac + rsi * 2], ax
    inc esi
    cmp esi, 3
    jb .eeprom_loop

.mac_ok:
    ; If still zero, synthesize a locally-administered MAC so stack can run
    mov eax, dword [e1000_mac]
    or eax, dword [e1000_mac + 2]
    test eax, eax
    jnz .program
    mov dword [e1000_mac], 0x005E0200
    mov word [e1000_mac + 4], 0x86BC

.program:
    mov eax, dword [e1000_mac]
    mov [rbx + E1000_RAL0], eax
    movzx eax, word [e1000_mac + 4]
    or eax, 0x80000000
    mov [rbx + E1000_RAH0], eax

    pop rsi
    pop rbx
    ret

; RAX = 1 if this is QEMU's 82540EM (0x100E) — safe for fake 10.0.2.15 fallback
e1000_is_qemu:
    cmp word [e1000_device_id], 0x100E
    sete al
    movzx eax, al
    ret

; RCX = destination buffer (6 bytes)
e1000_driver_get_mac:
    push rsi
    push rdi
    push rcx
    lea rsi, [e1000_mac]
    mov rdi, rcx
    mov rcx, 6
    rep movsb
    pop rcx
    pop rdi
    pop rsi
    ret

section .data
align 8
e1000_mmio dq 0
rx_ring_phys dq 0
tx_ring_phys dq 0
e1000_bdf dd 0
rx_cur dd 0
tx_cur dd 0
tx_last_head dd 0
align 8
tx_progress_tick dq 0
e1000_device_id dw 0
e1000_class db 0
e1000_tx_on db 0
e1000_mac db 0, 0, 0, 0, 0, 0, 0, 0

; device id, family. Anything not listed is treated as CLASS_TGP.
align 4
e1000_class_table:
    dw 0x100E, CLASS_PCI,   0x100F, CLASS_PCI
    dw 0x10D3, CLASS_82574
    dw 0x10F5, CLASS_PCH,   0x1502, CLASS_PCH,   0x1503, CLASS_PCH
    dw 0x153A, CLASS_PCH,   0x153B, CLASS_PCH,   0x155A, CLASS_PCH,   0x1559, CLASS_PCH
    dw 0x15A0, CLASS_PCH,   0x15A1, CLASS_PCH,   0x15A2, CLASS_PCH,   0x15A3, CLASS_PCH
    dw 0x156F, CLASS_SPT,   0x1570, CLASS_SPT,   0x15B7, CLASS_SPT,   0x15B8, CLASS_SPT
    dw 0x15B9, CLASS_SPT,   0x15D6, CLASS_SPT,   0x15D7, CLASS_SPT,   0x15D8, CLASS_SPT
    dw 0x15E3, CLASS_SPT,   0x0D53, CLASS_SPT,   0x0D55, CLASS_SPT
    dw 0x15BB, CLASS_CNP,   0x15BC, CLASS_CNP,   0x15BD, CLASS_CNP,   0x15BE, CLASS_CNP
    dw 0x15DF, CLASS_CNP,   0x15E0, CLASS_CNP,   0x15E1, CLASS_CNP,   0x15E2, CLASS_CNP
    dw 0x0D4C, CLASS_CNP,   0x0D4D, CLASS_CNP,   0x0D4E, CLASS_CNP,   0x0D4F, CLASS_CNP
    dw 0, 0

msg_e1000_init     db "Net: Intel e1000 Ethernet initializing...", 13, 10, 0
msg_e1000_devid    db "Net: e1000 PCI device ID: 0x", 0
msg_e1000_mac      db "Net: e1000 MAC 0x", 0
msg_e1000_hang     db "Net: e1000 descriptor ring hang reported; flushing before reset.", 13, 10, 0
msg_e1000_phyrst   db "Net: e1000 no link yet; resetting PHY and retrying...", 13, 10, 0
msg_e1000_phybusy  db "Net: e1000 PHY is held by firmware; using its link settings.", 13, 10, 0
msg_e1000_ok       db "Net: e1000 link up.", 13, 10, 0
msg_e1000_nolink   db "Net: e1000 has no link (cable?). Will start when one appears.", 13, 10, 0
msg_e1000_txfail   db "Net: e1000 transmit stalled; resetting the NIC.", 13, 10, 0
msg_e1000_status   db "Net: e1000 STATUS=0x", 0
msg_e1000_tdh      db "Net: e1000 TDH=0x", 0
msg_e1000_tdt      db "Net: e1000 TDT=0x", 0
msg_e1000_tctl     db "Net: e1000 TCTL=0x", 0
msg_e1000_fwsm     db "Net: e1000 FWSM=0x", 0
msg_e1000_gptc     db "Net: e1000 GPTC (tx good)=0x", 0
msg_e1000_gprc     db "Net: e1000 GPRC (rx good)=0x", 0
msg_e1000_fail     db "Net: e1000 init FAILED.", 13, 10, 0
msg_e1000_crlf     db 13, 10, 0

section .bss
alignb 8
rx_bufs resq NUM_RX_DESC
tx_bufs resq NUM_TX_DESC            ; must directly follow rx_bufs
