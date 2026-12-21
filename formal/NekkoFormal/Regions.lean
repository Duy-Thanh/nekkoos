/-!
# hv_main: bảng vùng (`RegionAdd`, hypercall 2)

Mã: bảng `M = MAX_REGIONS` mục, `rcount` mục đang dùng, `rnext` con trỏ ghi đè khi đầy. `RegionAdd(kind, base, len)`:
tìm `base` đã có → cập nhật tại chỗ; chưa có và còn chỗ → thêm ở `rcount`; đầy → ghi đè mục `rnext`, `rnext := (rnext+1) % M`.
Bất biến chứng minh: (1) chỉ số luôn < M; (2) mục ở chỉ số < rcount đều có (không có mục ma), ≥ rcount đều trống;
(3) các `base` đôi một khác nhau; (4) `rnext < M`, và `rnext = 0` cho tới khi bảng đầy.
-/

namespace Nekko.Regions

structure Reg where
  kind : Nat
  base : Nat
  len  : Nat

structure T where
  M      : Nat
  rcount : Nat
  rnext  : Nat
  slot   : Nat → Option Reg

def Inv (t : T) : Prop :=
  0 < t.M ∧ t.rcount ≤ t.M ∧ t.rnext < t.M ∧ (t.rcount < t.M → t.rnext = 0) ∧
  (∀ i, i < t.rcount → ∃ r, t.slot i = some r) ∧
  (∀ i, t.rcount ≤ i → t.slot i = none) ∧
  (∀ i j r s, t.slot i = some r → t.slot j = some s → r.base = s.base → i = j)

def T.empty (M : Nat) : T := ⟨M, 0, 0, fun _ => none⟩

theorem empty_inv (M : Nat) (h : 0 < M) : Inv (T.empty M) := by
  refine ⟨h, by simp [T.empty], by simp [T.empty]; exact h, by simp [T.empty], ?_, ?_, ?_⟩
  · intro i hi; simp [T.empty] at hi
  · intro i _; simp [T.empty]
  · intro i j r s h1; simp [T.empty] at h1

/-- Chỉ số của mục đã có `base` (nếu có). -/
def T.find (t : T) (b : Nat) : Option Nat :=
  (List.range t.rcount).find? (fun i => match t.slot i with | some r => r.base == b | none => false)

def T.write (t : T) (i : Nat) (r : Reg) : T :=
  { t with slot := fun j => if j = i then some r else t.slot j }

/-- `RegionAdd` (sau các kiểm `len ≠ 0`, `kind ≠ 0`, `GuestReadable`). -/
def T.add (t : T) (r : Reg) : T :=
  match t.find r.base with
  | some i => t.write i r
  | none =>
    if t.rcount < t.M then { t.write t.rcount r with rcount := t.rcount + 1 }
    else { t.write t.rnext r with rnext := (t.rnext + 1) % t.M }

theorem find_some (t : T) (b i : Nat) (h : t.find b = some i) : i < t.rcount ∧ ∃ r, t.slot i = some r ∧ r.base = b := by
  unfold T.find at h
  have := List.find?_some h
  have hm := List.mem_of_find?_eq_some h
  simp [List.mem_range] at hm
  refine ⟨hm, ?_⟩
  cases hs : t.slot i with
  | none => rw [hs] at this; simp at this
  | some r => rw [hs] at this; exact ⟨r, rfl, by simpa using this⟩

theorem find_none (t : T) (b : Nat) (h : t.find b = none) :
    ∀ i r, i < t.rcount → t.slot i = some r → r.base ≠ b := by
  intro i r hi hs hb
  unfold T.find at h
  have := List.find?_eq_none.mp h i (by simpa [List.mem_range] using hi)
  rw [hs] at this
  simp [hb] at this

theorem add_inv (t : T) (r : Reg) (h : Inv t) : Inv (t.add r) := by
  obtain ⟨hM, hc, hn, hz, hex, hnone, hdist⟩ := h
  unfold T.add
  cases hf : t.find r.base with
  | some i =>
    obtain ⟨hi, r0, hs0, hb0⟩ := find_some t r.base i hf
    simp only [T.write]
    refine ⟨hM, hc, hn, hz, ?_, ?_, ?_⟩
    · intro j hj; by_cases hji : j = i
      · exact ⟨r, by simp [hji]⟩
      · simpa [hji] using hex j hj
    · intro j hj; have hj' : t.rcount ≤ j := hj
      have : j ≠ i := by omega
      simpa [this] using hnone j hj'
    · intro a b x y hx hy hxy
      by_cases ha : a = i <;> by_cases hb : b = i
      · omega
      · simp [ha, hb] at hx hy
        subst hx
        have := hdist i b r0 y hs0 hy (by rw [hb0]; exact hxy)
        omega
      · simp [ha, hb] at hx hy
        subst hy
        have := hdist a i x r0 hx hs0 (by rw [hb0]; exact hxy)
        omega
      · simp [ha, hb] at hx hy
        exact hdist a b x y hx hy hxy
  | none =>
    have hnd := find_none t r.base hf
    by_cases hlt : t.rcount < t.M
    · simp only [T.write, if_pos hlt]
      have hz0 := hz hlt
      refine ⟨hM, by simp; omega, hn, ?_, ?_, ?_, ?_⟩
      · intro h2; simp at h2; omega
      · intro j hj; by_cases hjc : j = t.rcount
        · exact ⟨r, by simp [hjc]⟩
        · simpa [hjc] using hex j (by simp at hj; omega)
      · intro j hj; have : j ≠ t.rcount := by simp at hj; omega
        simpa [this] using hnone j (by simp at hj; omega)
      · intro a b x y hx hy hxy
        by_cases ha : a = t.rcount <;> by_cases hb : b = t.rcount
        · omega
        · simp [ha, hb] at hx hy; subst hx
          have hbl : b < t.rcount := by
            cases Nat.lt_or_ge b t.rcount with
            | inl h => exact h
            | inr h => have := hnone b h; rw [this] at hy; simp at hy
          exact absurd hxy.symm (hnd b y hbl hy)
        · simp [ha, hb] at hx hy; subst hy
          have hal : a < t.rcount := by
            cases Nat.lt_or_ge a t.rcount with
            | inl h => exact h
            | inr h => have := hnone a h; rw [this] at hx; simp at hx
          exact absurd hxy (hnd a x hal hx)
        · simp [ha, hb] at hx hy
          exact hdist a b x y hx hy hxy
    · simp only [T.write, if_neg hlt]
      have hfull : t.rcount = t.M := by omega
      refine ⟨hM, hc, Nat.mod_lt _ hM, by intro h2; have h2' : t.rcount < t.M := h2; omega, ?_, ?_, ?_⟩
      · intro j hj; by_cases hjn : j = t.rnext
        · exact ⟨r, by simp [hjn]⟩
        · simpa [hjn] using hex j hj
      · intro j hj; have hj' : t.rcount ≤ j := hj
        have : j ≠ t.rnext := by omega
        simpa [this] using hnone j hj'
      · intro a b x y hx hy hxy
        by_cases ha : a = t.rnext <;> by_cases hb : b = t.rnext
        · omega
        · simp [ha, hb] at hx hy; subst hx
          exact absurd hxy.symm (hnd b y (by
            cases Nat.lt_or_ge b t.rcount with
            | inl h => exact h
            | inr h => have := hnone b h; rw [this] at hy; simp at hy) hy)
        · simp [ha, hb] at hx hy; subst hy
          exact absurd hxy (hnd a x (by
            cases Nat.lt_or_ge a t.rcount with
            | inl h => exact h
            | inr h => have := hnone a h; rw [this] at hx; simp at hx) hx)
        · simp [ha, hb] at hx hy
          exact hdist a b x y hx hy hxy

/-- Sau `add`, bản ghi vừa thêm có mặt trong bảng (không bị mất ngay). -/
theorem add_present (t : T) (r : Reg) (h : Inv t) : ∃ i, i < t.M ∧ (t.add r).slot i = some r := by
  obtain ⟨hM, hc, hn, hz, hex, hnone, hdist⟩ := h
  unfold T.add
  cases hf : t.find r.base with
  | some i =>
    obtain ⟨hi, _⟩ := find_some t r.base i hf
    exact ⟨i, by omega, by simp [T.write]⟩
  | none =>
    by_cases hlt : t.rcount < t.M
    · exact ⟨t.rcount, hlt, by simp [T.write, hlt]⟩
    · exact ⟨t.rnext, hn, by simp [T.write, hlt]⟩

end Nekko.Regions
