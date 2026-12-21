{ hv_vmx: khai báo nguyên thủy VT-x (Hv_x86.asm) và mã trường VMCS. }
unit hv_vmx;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
const
  MSR_FEATURE_CONTROL = $3A;  MSR_VMX_BASIC = $480;
  MSR_PIN = $481; MSR_PROC = $482; MSR_EXIT = $483; MSR_ENTRY = $484;
  MSR_CR0_FIXED0 = $486; MSR_CR0_FIXED1 = $487; MSR_CR4_FIXED0 = $488; MSR_CR4_FIXED1 = $489;
  MSR_PROC2 = $48B; MSR_EPT_CAP = $48C;
  MSR_TRUE_PIN = $48D; MSR_TRUE_PROC = $48E; MSR_TRUE_EXIT = $48F; MSR_TRUE_ENTRY = $490;
  MSR_EFER = $C0000080; MSR_FS_BASE = $C0000100; MSR_GS_BASE = $C0000101;
  MSR_SYSENTER_CS = $174; MSR_SYSENTER_ESP = $175; MSR_SYSENTER_EIP = $176;

  V_GUEST_SEL = $800; V_HOST_ES = $C00; V_HOST_CS = $C02; V_HOST_SS = $C04; V_HOST_DS = $C06;
  V_HOST_FS = $C08; V_HOST_GS = $C0A; V_HOST_TR = $C0C;
  V_MSR_BITMAP = $2004; V_EPTP = $201A; V_GPA = $2400;
  V_LINK = $2800; V_G_DEBUGCTL = $2802; V_G_EFER = $2806; V_H_EFER = $2C02;
  V_PIN = $4000; V_PROC = $4002; V_EXC_BITMAP = $4004; V_PF_MASK = $4006; V_PF_MATCH = $4008;
  V_CR3_COUNT = $400A; V_EXIT_CTL = $400C; V_EXIT_MSR_ST = $400E; V_EXIT_MSR_LD = $4010;
  V_ENTRY_CTL = $4012; V_ENTRY_MSR_LD = $4014; V_ENTRY_INTINFO = $4016; V_ENTRY_ERR = $4018;
  V_PROC2 = $401E; V_ENTRY_ILEN = $401A;
  V_EXIT_INTERR = $4406; V_INSTR_ERR = $4400; V_EXIT_REASON = $4402; V_EXIT_INTINFO = $4404; V_EXIT_ILEN = $440C;
  V_G_LIMIT = $4800; V_G_GDTR_LIM = $4810; V_G_IDTR_LIM = $4812; V_G_AR = $4814;
  V_G_INTR = $4824; V_G_ACTIVITY = $4826; V_G_SYSENTER_CS = $482A; V_H_SYSENTER_CS = $4C00;
  V_CR0_MASK = $6000; V_CR4_MASK = $6002; V_CR0_SHADOW = $6004; V_CR4_SHADOW = $6006;
  V_G_SS_AR = $4818;               { quyền truy cập SS của guest: DPL (bit 6:5) = CPL hiện hành }
  V_PREEMPT = $482E; V_IDT_VEC = $4408; V_IDT_ERR = $440A; V_IO_A = $2000; V_IO_B = $2002;
  V_QUAL = $6400;
  V_G_CR0 = $6800; V_G_CR3 = $6802; V_G_CR4 = $6804; V_G_BASE = $6806;
  V_G_GDTR_BASE = $6816; V_G_IDTR_BASE = $6818; V_G_DR7 = $681A; V_G_RSP = $681C; V_G_RIP = $681E;
  V_G_RFLAGS = $6820; V_G_PENDING_DBG = $6822; V_G_SYSENTER_ESP = $6824; V_G_SYSENTER_EIP = $6826;
  V_H_CR0 = $6C00; V_H_CR3 = $6C02; V_H_CR4 = $6C04; V_H_FS_BASE = $6C06; V_H_GS_BASE = $6C08;
  V_H_TR_BASE = $6C0A; V_H_GDTR_BASE = $6C0C; V_H_IDTR_BASE = $6C0E;
  V_H_SYSENTER_ESP = $6C10; V_H_SYSENTER_EIP = $6C12;

function  Hv_ReadMsr(msr: Cardinal): QWord; cdecl; external name 'Hv_ReadMsr';
procedure Hv_WriteMsr(msr: Cardinal; value: QWord); cdecl; external name 'Hv_WriteMsr';
procedure Hv_Cpuid(leaf, sub: Cardinal; outp: Pointer); cdecl; external name 'Hv_Cpuid';
function  Hv_ReadCr0: QWord; cdecl; external name 'Hv_ReadCr0';
function  Hv_ReadCr3: QWord; cdecl; external name 'Hv_ReadCr3';
function  Hv_ReadCr4: QWord; cdecl; external name 'Hv_ReadCr4';
procedure Hv_WriteCr0(v: QWord); cdecl; external name 'Hv_WriteCr0';
procedure Hv_WriteCr4(v: QWord); cdecl; external name 'Hv_WriteCr4';
function  Hv_In8(port: Word): Byte; cdecl; external name 'Hv_In8';
procedure Hv_Out8(port: Word; v: Byte); cdecl; external name 'Hv_Out8';
procedure Hv_Out16(port: Word; v: Word); cdecl; external name 'Hv_Out16';
function  Hv_Mmio32R(addr: QWord): Cardinal; cdecl; external name 'Hv_Mmio32R';
procedure Hv_Mmio32W(addr: QWord; v: Cardinal); cdecl; external name 'Hv_Mmio32W';
procedure Hv_SpinAcquire(lock: PCardinal); cdecl; external name 'Hv_SpinAcquire';
function  Hv_SpinTry(lock: PCardinal): Cardinal; cdecl; external name 'Hv_SpinTry';
procedure Hv_Pause; cdecl; external name 'Hv_Pause';
function  Hv_AtomicInc(p: PQWord): QWord; cdecl; external name 'Hv_AtomicInc';
procedure Hv_SpinRelease(lock: PCardinal); cdecl; external name 'Hv_SpinRelease';
procedure Hv_WriteCr2(v: QWord); cdecl; external name 'Hv_WriteCr2';
procedure Hv_WriteCr3(v: QWord); cdecl; external name 'Hv_WriteCr3';
function  Hv_CoreIdx: QWord; cdecl; external name 'Hv_CoreIdx';
function  Hv_ApLaunch(hostStackTop: QWord): Cardinal; cdecl; external name 'Hv_ApLaunch';
function  Hv_TrampPtr: QWord; cdecl; external name 'Hv_TrampPtr';
function  Hv_TrampLen: QWord; cdecl; external name 'Hv_TrampLen';
procedure Hv_Sgdt(p: Pointer); cdecl; external name 'Hv_Sgdt';
procedure Hv_Sidt(p: Pointer); cdecl; external name 'Hv_Sidt';
function  Hv_ReadSel(n: Cardinal): Cardinal; cdecl; external name 'Hv_ReadSel';
function  Hv_Lar(sel: Cardinal): Cardinal; cdecl; external name 'Hv_Lar';
function  Hv_Lsl(sel: Cardinal): Cardinal; cdecl; external name 'Hv_Lsl';
function  Hv_Rdtsc: QWord; cdecl; external name 'Hv_Rdtsc';
procedure Hv_Halt; cdecl; external name 'Hv_Halt';
procedure Hv_Xsetbv(index: Cardinal; value: QWord); cdecl; external name 'Hv_Xsetbv';
procedure Hv_Wbinvd; cdecl; external name 'Hv_Wbinvd';
function  Hv_Vmxon(phys: QWord): Cardinal; cdecl; external name 'Hv_Vmxon';
procedure Hv_Vmxoff; cdecl; external name 'Hv_Vmxoff';
function  Hv_Vmclear(phys: QWord): Cardinal; cdecl; external name 'Hv_Vmclear';
function  Hv_Vmptrld(phys: QWord): Cardinal; cdecl; external name 'Hv_Vmptrld';
function  Hv_Vmread(field: QWord): QWord; cdecl; external name 'Hv_Vmread';
function  Hv_Vmwrite(field, value: QWord): Cardinal; cdecl; external name 'Hv_Vmwrite';
function  Hv_Launch(hostStackTop, guestRip, guestRsp: QWord): Cardinal; cdecl; external name 'Hv_Launch';
function  Hv_EntryRsp: QWord; cdecl; external name 'Hv_EntryRsp';
procedure Hv_Invept(kind: QWord; desc: Pointer); cdecl; external name 'Hv_Invept';
procedure Hv_Ud2; cdecl; external name 'Hv_Ud2';
function  Hv_HostStubBase: QWord; cdecl; external name 'Hv_HostStubBase';
implementation
end.
