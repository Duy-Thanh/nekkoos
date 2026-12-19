{ hv_guest: phía kernel của nekkohv. Nếu HV có mặt (CPUID 0x40000000 = "NekkoHV") thì kernel báo cho nó vài điều để
  nó đối chiếu (ngăn xếp hợp lệ của mỗi thread, bảng thread). Không có HV thì không làm gì. }
unit hv_guest;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface

{ True nếu kernel chạy dưới nekkohv; nếu có, đăng ký kstate_DebugHook. }
function HvGuest_Init: Boolean;

implementation

uses kstate;

const HC_BASE = $4E4B0000;

function Hv_Hypercall(op, a, b, c, d: QWord): QWord; cdecl; external name 'Hv_Hypercall';
procedure Hg_Cpuid(leaf: Cardinal; res: PCardinal); cdecl; external name 'Hg_Cpuid';

procedure Hook(op, a, b, c: QWord); cdecl;
begin
  Hv_Hypercall(HC_BASE + op, a, b, c, 0);
end;

function HvGuest_Init: Boolean;
var r: array[0..3] of Cardinal;
begin
  HvGuest_Init := False;
  Hg_Cpuid(1, @r);
  if (r[2] and (Cardinal(1) shl 31)) = 0 then Exit;       { bit "đang chạy dưới hypervisor" }
  Hg_Cpuid($40000000, @r);
  if (r[1] <> $6B6B654E) or (r[2] <> $0056486F) then Exit;   { "Nekk" "oHV" }
  kstate_DebugHook := @Hook;
  HvGuest_Init := True;
end;

end.
