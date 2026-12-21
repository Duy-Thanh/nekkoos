/-!
# hv_trace: vòng ghi vết

Mô hình: `slots : Nat → Option α` (Cap ô), `total` = số lần đã ghi. `add` ghi vào ô `total % cap` rồi tăng `total`.
`get k` đọc ô `(total - 1 - k) % cap` khi `k < total` và `k < cap`.
Chứng minh: (1) mọi truy cập ô nằm trong [0, cap); (2) `get k` trả đúng mục thứ `total-1-k` đã ghi (mục mới nhất là k = 0),
miễn là chưa bị ghi đè; (3) bộ nhớ dùng `cap * 32 ≤ bytes`.
Giả thiết đồng thời: mọi `add` chạy dưới một khoá (HvLock), và `get` hoặc chạy dưới khoá đó hoặc chấp nhận có thể thấy mục đang được ghi.
-/

namespace Nekko.Trace

structure Ring (α : Type) where
  cap   : Nat
  total : Nat
  slots : Nat → Option α

def Ring.empty {α} (cap : Nat) : Ring α := ⟨cap, 0, fun _ => none⟩

/-- `Trace_Add` (khi `Cap ≠ 0`): ghi mục thứ `total` vào ô `total % cap`. -/
def Ring.add {α} (r : Ring α) (x : α) : Ring α :=
  { r with total := r.total + 1,
           slots := fun i => if i = r.total % r.cap then some x else r.slots i }

/-- `Trace_Get k`: `none` nếu `k ≥ total` hoặc `k ≥ cap`. -/
def Ring.get {α} (r : Ring α) (k : Nat) : Option α :=
  if k < r.total ∧ k < r.cap then r.slots ((r.total - 1 - k) % r.cap) else none

/-- Biến thể: mục thứ j (theo thứ tự ghi) là `f j`; vòng "đúng" nếu cửa sổ `[total-cap, total)` khớp `f`. -/
def Ring.Good {α} (r : Ring α) (f : Nat → α) : Prop :=
  0 < r.cap ∧ ∀ j, r.total ≤ j + r.cap → j < r.total → r.slots (j % r.cap) = some (f j)

theorem empty_good {α} (cap : Nat) (hc : 0 < cap) (f : Nat → α) : (Ring.empty cap).Good f := by
  refine ⟨hc, ?_⟩
  intro j h1 h2; simp [Ring.empty] at h2

private theorem mod_ne_of_close (a b c : Nat) (hc : 0 < c) (h1 : a < b) (h2 : b - a < c) : a % c ≠ b % c := by
  intro h
  have hdvd : c ∣ b - a := Nat.dvd_of_mod_eq_zero (Nat.sub_mod_eq_zero_of_mod_eq h.symm)
  have := Nat.le_of_dvd (by omega) hdvd
  omega

/-- `add` giữ tính đúng: sau khi ghi `f total`, cửa sổ mới vẫn khớp `f`. -/
theorem add_good {α} (r : Ring α) (f : Nat → α) (h : r.Good f) : (r.add (f r.total)).Good f := by
  obtain ⟨hc, hw⟩ := h
  refine ⟨hc, ?_⟩
  intro j h1 h2
  simp only [Ring.add] at h1 h2 ⊢
  by_cases hj : j = r.total
  · subst hj; simp
  · have hlt : j < r.total := by omega
    have hne : j % r.cap ≠ r.total % r.cap := mod_ne_of_close j r.total r.cap hc hlt (by omega)
    simp [hne]
    exact hw j (by omega) hlt

/-- `get k` trả đúng mục thứ `total-1-k`. -/
theorem get_correct {α} (r : Ring α) (f : Nat → α) (h : r.Good f) (k : Nat)
    (hk : k < r.total) (hkc : k < r.cap) : r.get k = some (f (r.total - 1 - k)) := by
  obtain ⟨hc, hw⟩ := h
  have e : r.get k = r.slots ((r.total - 1 - k) % r.cap) := by
    unfold Ring.get; rw [if_pos ⟨hk, hkc⟩]
  rw [e]
  exact hw (r.total - 1 - k) (by omega) (by omega)

/-- Chỉ số ô luôn nằm trong [0, cap): không ghi/đọc ngoài vùng. -/
theorem slot_in_range (total cap : Nat) (hc : 0 < cap) : total % cap < cap := Nat.mod_lt _ hc

theorem get_slot_in_range (total k cap : Nat) (hc : 0 < cap) : (total - 1 - k) % cap < cap := Nat.mod_lt _ hc

/-- `Trace_Init`: `cap = bytes / 32` mục, `cap * 32 ≤ bytes` (không vượt vùng được cấp). -/
theorem init_fits (bytes : Nat) : (bytes / 32) * 32 ≤ bytes := Nat.div_mul_le_self bytes 32

end Nekko.Trace
