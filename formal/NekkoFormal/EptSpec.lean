/-!
# hv_ept: đặc tả phẳng và các tính chất an ninh

Đặc tả: bảng EPT là một hàm từ chỉ số trang sang `Option Entry` (có ánh xạ hay không, quyền, kiểu bộ nhớ).
Cây bảng 4 cấp của hv_ept.pas là CÁCH CÀI ĐẶT của hàm này; mối quan hệ cài đặt ↔ đặc tả được kiểm bằng
test/host/hv_ept_prop.pas (đối chiếu từng trang với mô hình này sau mỗi thao tác). Chứng minh ở đây nói về đặc tả.

Quy ước quyền: bit 0 = R, bit 1 = W, bit 2 = X (`perm < 8`).
-/

namespace Nekko.Ept

structure Entry where
  perm : Nat
  mt   : Nat
  deriving DecidableEq

/-- Trạng thái: trang → entry (None = chưa ánh xạ). -/
abbrev State := Nat → Option Entry

def inRange (g n p : Nat) : Prop := g ≤ p ∧ p < g + n

instance (g n p : Nat) : Decidable (inRange g n p) := by unfold inRange; infer_instance

/-- `Ept_MapRange(g, n, perm, mt)`: ánh xạ mọi trang trong [g, g+n). -/
def mapRange (s : State) (g n perm mt : Nat) : State :=
  fun p => if inRange g n p then some ⟨perm, mt⟩ else s p

/-- `Ept_SetPerm(g, n, perm)`: đặt quyền cho các trang ĐÃ ánh xạ trong [g, g+n). -/
def setPerm (s : State) (g n perm : Nat) : State :=
  fun p => if inRange g n p then (s p).map (fun e => { e with perm := perm }) else s p

/-- `Ept_RestrictPerm(g, n, mask)`: quyền mới = quyền cũ AND mask (không bao giờ nới). -/
def restrictPerm (s : State) (g n mask : Nat) : State :=
  fun p => if inRange g n p then (s p).map (fun e => { e with perm := e.perm &&& mask }) else s p

/-- `Ept_Query`: có ánh xạ và quyền khác 0. -/
def visible (s : State) (p : Nat) : Prop := ∃ e, s p = some e ∧ e.perm ≠ 0

/-- Trang `p` bị ẩn: không nhìn thấy được. -/
def hidden (s : State) (p : Nat) : Prop := ¬ visible s p

/-! ### Cô lập: thao tác không chạm tới trang thì trang không đổi -/

theorem mapRange_outside (s : State) (g n perm mt p : Nat) (h : ¬ inRange g n p) :
    mapRange s g n perm mt p = s p := by simp [mapRange, h]

theorem setPerm_outside (s : State) (g n perm p : Nat) (h : ¬ inRange g n p) :
    setPerm s g n perm p = s p := by simp [setPerm, h]

theorem restrictPerm_outside (s : State) (g n mask p : Nat) (h : ¬ inRange g n p) :
    restrictPerm s g n mask p = s p := by simp [restrictPerm, h]

/-! ### `restrictPerm` không bao giờ nới quyền (đây là lý do dùng nó cho mọi địa chỉ do guest đưa vào) -/

/-- `a ⊆ b` theo bit: mọi quyền của `a` đều có trong `b`. -/
def subperm (a b : Nat) : Prop := a &&& b = a

theorem subperm_refl (a : Nat) : subperm a a := Nat.and_self a

theorem subperm_and_left (a m : Nat) : subperm (a &&& m) a := by
  unfold subperm
  calc (a &&& m) &&& a = (m &&& a) &&& a := by rw [Nat.and_comm a m]
    _ = m &&& (a &&& a) := Nat.and_assoc _ _ _
    _ = m &&& a := by rw [Nat.and_self]
    _ = a &&& m := Nat.and_comm _ _

theorem subperm_zero_right (a : Nat) (h : subperm a 0) : a = 0 := by
  unfold subperm at h; rw [Nat.and_zero] at h; exact h.symm

/-- Sau `restrictPerm`, mỗi trang đã ánh xạ vẫn có kiểu bộ nhớ cũ và quyền là TẬP CON của quyền cũ. -/
theorem restrictPerm_no_widen (s : State) (g n mask p : Nat) (e : Entry)
    (h : restrictPerm s g n mask p = some e) :
    ∃ e0, s p = some e0 ∧ e.mt = e0.mt ∧ subperm e.perm e0.perm := by
  unfold restrictPerm at h
  by_cases hr : inRange g n p
  · rw [if_pos hr] at h
    cases hs : s p with
    | none => rw [hs] at h; simp at h
    | some e0 =>
      rw [hs] at h
      simp only [Option.map_some, Option.some.injEq] at h
      subst h
      exact ⟨e0, rfl, rfl, subperm_and_left _ _⟩
  · rw [if_neg hr] at h
    exact ⟨e, h, rfl, subperm_refl _⟩

/-- Trang đang ẩn thì SAU `restrictPerm` (trên BẤT KỲ dải nào, với BẤT KỲ mask nào) vẫn ẩn. -/
theorem restrictPerm_preserves_hidden (s : State) (g n mask p : Nat) (h : hidden s p) :
    hidden (restrictPerm s g n mask) p := by
  intro ⟨e, he, hne⟩
  obtain ⟨e0, hs, _, hsub⟩ := restrictPerm_no_widen s g n mask p e he
  apply h
  refine ⟨e0, hs, ?_⟩
  intro h0
  rw [h0] at hsub
  exact hne (subperm_zero_right _ hsub)

/-- `mapRange`/`setPerm` KHÔNG chạm trang ngoài dải ⇒ trang ẩn vẫn ẩn. -/
theorem mapRange_preserves_hidden_outside (s : State) (g n perm mt p : Nat)
    (hout : ¬ inRange g n p) (h : hidden s p) : hidden (mapRange s g n perm mt) p := by
  unfold hidden visible at *; rw [mapRange_outside s g n perm mt p hout]; exact h

theorem setPerm_preserves_hidden_outside (s : State) (g n perm p : Nat)
    (hout : ¬ inRange g n p) (h : hidden s p) : hidden (setPerm s g n perm) p := by
  unfold hidden visible at *; rw [setPerm_outside s g n perm p hout]; exact h

/-! ### Điều KHÔNG được làm: `setPerm` CÓ thể mở lại trang đã ẩn -/

/-- Phản ví dụ: trang ẩn (đã ánh xạ, quyền 0) bị `setPerm` đặt quyền 5 → nhìn thấy được.
    Vì vậy mọi địa chỉ do guest cung cấp chỉ được đi qua `restrictPerm` (xem WatchAdd). -/
theorem setPerm_can_reopen :
    ∃ (s : State) (p : Nat), hidden s p ∧ visible (setPerm s p 1 5) p := by
  refine ⟨fun _ => some ⟨0, 6⟩, 7, ?_, ?_⟩
  · rintro ⟨e, he, hne⟩
    simp at he; subst he; simp at hne
  · refine ⟨⟨5, 6⟩, ?_, by decide⟩
    simp [setPerm, inRange]

/-- `setPerm ... 0` ẩn mọi trang trong dải. -/
theorem setPerm_zero_hides (s : State) (g n p : Nat) (h : inRange g n p) :
    hidden (setPerm s g n 0) p := by
  rintro ⟨e, he, hne⟩
  unfold setPerm at he
  rw [if_pos h] at he
  cases hs : s p with
  | none => rw [hs] at he; simp at he
  | some e0 => rw [hs] at he; simp at he; subst he; simp at hne

/-! ### Bất biến "vùng cấm luôn ẩn" qua mọi chuỗi thao tác được phép -/

inductive Op where
  | map (g n perm mt : Nat)
  | set (g n perm : Nat)
  | restrict (g n mask : Nat)

def Op.apply (o : Op) (s : State) : State :=
  match o with
  | .map g n perm mt => mapRange s g n perm mt
  | .set g n perm => setPerm s g n perm
  | .restrict g n mask => restrictPerm s g n mask

/-- Thao tác "an toàn đối với vùng cấm F": `restrict` luôn an toàn; `map`/`set` chỉ khi dải của chúng không
    chạm F. (Trong HV: sau khi ẩn arena và ảnh HV, mọi lệnh sửa EPT từ đầu vào guest đều là `restrict`.) -/
def Op.safeFor (F : Nat → Prop) : Op → Prop
  | .map g n _ _ => ∀ p, F p → ¬ inRange g n p
  | .set g n _ => ∀ p, F p → ¬ inRange g n p
  | .restrict _ _ _ => True

theorem step_preserves (F : Nat → Prop) (o : Op) (s : State) (ho : o.safeFor F)
    (hs : ∀ p, F p → hidden s p) : ∀ p, F p → hidden (o.apply s) p := by
  intro p hp
  cases o with
  | map g n perm mt => exact mapRange_preserves_hidden_outside s g n perm mt p (ho p hp) (hs p hp)
  | set g n perm => exact setPerm_preserves_hidden_outside s g n perm p (ho p hp) (hs p hp)
  | restrict g n mask => exact restrictPerm_preserves_hidden s g n mask p (hs p hp)

/-- Qua cả một chuỗi thao tác an toàn, vùng cấm vẫn ẩn. -/
theorem trace_preserves (F : Nat → Prop) :
    ∀ (ops : List Op) (s : State), (∀ o ∈ ops, o.safeFor F) → (∀ p, F p → hidden s p) →
      ∀ p, F p → hidden (ops.foldl (fun st o => o.apply st) s) p
  | [], s, _, hs => hs
  | o :: rest, s, ho, hs =>
    trace_preserves F rest (o.apply s) (fun o' h' => ho o' (List.mem_cons_of_mem _ h'))
      (step_preserves F o s (ho o List.mem_cons_self) hs)

end Nekko.Ept
