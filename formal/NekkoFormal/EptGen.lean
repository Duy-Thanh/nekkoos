/-!
# Giao thức đồng bộ EPT giữa các lõi: `EptGen` / `CoreGen`

Mã (hv_main.pas): người sửa EPT ghi bảng rồi `EptFlush` = INVEPT cục bộ + tăng `EptGen`.
Mỗi lõi, ở đầu mỗi exit: `if CoreGen[c] <> EptGen then begin CoreGen[c] := EptGen; INVEPT end`.

Mô hình trừu tượng:
* `tv`    : phiên bản bảng EPT (số lần sửa đã ghi vào bảng),
* `gen`   : EptGen,
* `ann`   : số lần "thông báo" đã thực hiện (mỗi người sửa thông báo đúng một lần sau khi sửa),
* `cg c`  : CoreGen[c],  `cache c` : phiên bản bảng mà lõi c đã INVEPT thấy.

An toàn cần: khi `cg c = gen` (lõi c cho rằng đã cập nhật) thì mọi lần sửa ĐÃ thông báo đều đã được lõi c thấy:
`cache c ≥ ann`.
-/

namespace Nekko.EptGen

structure S where
  tv    : Nat
  gen   : Nat
  ann   : Nat
  cg    : Nat → Nat
  cache : Nat → Nat

def S.init : S := ⟨0, 0, 0, fun _ => 0, fun _ => 0⟩

/-- Người sửa: ghi bảng (tv += 1). -/
def S.modify (s : S) : S := { s with tv := s.tv + 1 }

/-- Thông báo NGUYÊN TỬ (lock xadd): gen += 1, ann += 1. Điều kiện: có một lần sửa chưa thông báo (ann < tv). -/
def S.announceAtomic (s : S) : S := { s with gen := s.gen + 1, ann := s.ann + 1 }

/-- Đầu exit của lõi c. -/
def S.exit (s : S) (c : Nat) : S :=
  if s.cg c ≠ s.gen then
    { s with cg := fun d => if d = c then s.gen else s.cg d, cache := fun d => if d = c then s.tv else s.cache d }
  else s

/-- Bất biến an toàn. -/
def Inv (s : S) : Prop :=
  s.ann ≤ s.tv ∧ s.gen = s.ann ∧ (∀ c, s.cg c ≤ s.gen) ∧ ∀ c, s.cg c = s.gen → s.ann ≤ s.cache c

theorem init_inv : Inv S.init := by
  refine ⟨by simp [S.init], by simp [S.init], ?_, ?_⟩ <;> intro c <;> simp [S.init]

theorem modify_inv (s : S) (h : Inv s) : Inv s.modify := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  exact ⟨by simp [S.modify]; omega, h2, h3, h4⟩

theorem announce_inv (s : S) (h : Inv s) (hp : s.ann < s.tv) : Inv s.announceAtomic := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  refine ⟨by simp [S.announceAtomic]; omega, by simp [S.announceAtomic, h2], ?_, ?_⟩
  · intro c; simp [S.announceAtomic]; have := h3 c; omega
  · intro c hc
    simp [S.announceAtomic] at hc
    have := h3 c; omega

theorem exit_inv (s : S) (c : Nat) (h : Inv s) : Inv (s.exit c) := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  unfold S.exit
  by_cases hm : s.cg c ≠ s.gen
  · rw [if_pos hm]
    refine ⟨h1, h2, ?_, ?_⟩
    · intro d; simp only; by_cases hd : d = c <;> simp [hd, h3 d]
    · intro d hd; simp only at hd ⊢
      by_cases hdc : d = c
      · simp [hdc]; omega
      · simp [hdc] at hd ⊢; exact h4 d hd
  · rw [if_neg hm]; exact ⟨h1, h2, h3, h4⟩

/-- Mọi chuỗi bước đúng giao thức (nguyên tử) giữ bất biến an toàn. -/
inductive Step : S → S → Prop
  | modify (s) : Step s s.modify
  | announce (s) : s.ann < s.tv → Step s s.announceAtomic
  | exit (s) (c : Nat) : Step s (s.exit c)

theorem step_inv {s t : S} (h : Inv s) (st : Step s t) : Inv t := by
  cases st with
  | modify => exact modify_inv _ h
  | announce hp => exact announce_inv _ h hp
  | exit c => exact exit_inv _ c h

inductive Reach : S → Prop
  | init : Reach S.init
  | step {s t} : Reach s → Step s t → Reach t

theorem reach_inv {s : S} (h : Reach s) : Inv s := by
  induction h with
  | init => exact init_inv
  | step _ st ih => exact step_inv ih st

/-- ĐIỀU AN TOÀN: ở mọi trạng thái đạt được, lõi nào đang cho là "mới nhất" thì đã thấy mọi lần sửa đã thông báo. -/
theorem safe {s : S} (h : Reach s) (c : Nat) (hc : s.cg c = s.gen) : s.ann ≤ s.cache c :=
  (reach_inv h).2.2.2 c hc

/-! ## Bản KHÔNG nguyên tử (`Inc(EptGen)` = đọc rồi ghi) có phản ví dụ

Hai người sửa A, B cùng đọc gen = 0; A ghi bảng, ghi gen := 1; lõi C exit (flush, cache = 1); B ghi bảng, ghi gen := 1
(vì đọc cũ 0 + 1). Lõi C thấy cg = gen = 1 nên không flush, trong khi hai lần sửa đã thông báo (ann = 2) nhưng cache = 1. -/

/-- Trạng thái sau chuỗi trên (tính tay theo mô hình bước). -/
def racyBad : S :=
  { tv := 2, gen := 1, ann := 2, cg := fun c => if c = 0 then 1 else 0, cache := fun c => if c = 0 then 1 else 0 }

theorem racy_violates_safety : racyBad.cg 0 = racyBad.gen ∧ ¬ racyBad.ann ≤ racyBad.cache 0 := by
  simp [racyBad]

end Nekko.EptGen
