
/-!
# Các phép kiểm biên của HV, chứng minh cho MỌI giá trị 64 bit

Mô hình: QWord của Pascal = `BitVec 64` (cộng/nhân quấn vòng mod 2^64, so sánh không dấu).
Mỗi định lý ứng với một chỗ trong mã; tên hàm Pascal ghi ở chú thích.
Khoảng cách mô hình↔mã: mô hình chỉ đúng nếu mã Pascal thật sự tính như công thức ở đây
(được kiểm bằng cách đọc, và bằng test đối chiếu ở test/host).
-/

namespace Nekko

abbrev QWord := BitVec 64

def GPA_LIMIT : QWord := 1 <<< 48
def PAGE : QWord := 4096

/-! ## hv_ept: `ArgsOk(gpa, len)` -/

/-- hv_ept.pas `ArgsOk`: `(gpa < GPA_LIMIT) and (len <= GPA_LIMIT - gpa)`. -/
def argsOk (gpa len : QWord) : Prop := gpa < GPA_LIMIT ∧ len ≤ GPA_LIMIT - gpa

theorem limit_toNat : GPA_LIMIT.toNat = 2 ^ 48 := by decide

/-- Hiệu không quấn vòng khi `y ≤ x` (không dấu). -/
theorem sub_toNat (x y : QWord) (h : y ≤ x) : (x - y).toNat = x.toNat - y.toNat := by
  have h' := BitVec.le_def.mp h
  rw [BitVec.toNat_sub]
  have hx := x.isLt; have hy := y.isLt
  omega

/-- Trích sự kiện số tự nhiên từ `argsOk`. -/
theorem argsOk_nat (gpa len : QWord) (h : argsOk gpa len) :
    gpa.toNat < 2 ^ 48 ∧ len.toNat + gpa.toNat ≤ 2 ^ 48 := by
  obtain ⟨h1, h2⟩ := h
  have h1' : gpa.toNat < 2 ^ 48 := by
    have := BitVec.lt_def.mp h1; rwa [limit_toNat] at this
  have hle : gpa ≤ GPA_LIMIT := BitVec.le_def.mpr (by rw [limit_toNat]; omega)
  have h2' := BitVec.le_def.mp h2
  rw [sub_toNat _ _ hle, limit_toNat] at h2'
  exact ⟨h1', by omega⟩

/-- Nếu `ArgsOk` đúng thì `gpa + len` KHÔNG quấn vòng và không vượt 2^48. -/
theorem argsOk_no_wrap (gpa len : QWord) (h : argsOk gpa len) :
    gpa.toNat + len.toNat ≤ 2 ^ 48 ∧ (gpa + len).toNat = gpa.toNat + len.toNat := by
  obtain ⟨h1, h2⟩ := argsOk_nat gpa len h
  have hg := gpa.isLt; have hl := len.isLt
  refine ⟨by omega, ?_⟩
  rw [BitVec.toNat_add]
  exact Nat.mod_eq_of_lt (by omega)

/-- Bất biến của vòng lặp `while len > 0 do ... gpa := gpa + step; len := len - step`.
    Yếu hơn `argsOk` một chút: sau bước cuối `gpa` có thể bằng đúng 2^48 và `len = 0`. -/
def inv (gpa len : QWord) : Prop := gpa ≤ GPA_LIMIT ∧ len ≤ GPA_LIMIT - gpa

theorem inv_of_argsOk (gpa len : QWord) (h : argsOk gpa len) : inv gpa len :=
  ⟨BitVec.le_def.mpr (by have := (BitVec.lt_def.mp h.1); omega), h.2⟩

/-- Khi vòng còn chạy (`len > 0`) thì `gpa < 2^48`: mọi địa chỉ được đụng tới đều trong 48 bit. -/
theorem inv_body_in_range (gpa len : QWord) (h : inv gpa len) (hpos : 0 < len.toNat) :
    gpa.toNat < 2 ^ 48 := by
  obtain ⟨h1, h2⟩ := h
  have h1' := BitVec.le_def.mp h1
  have h2' := BitVec.le_def.mp h2
  rw [limit_toNat] at h1'
  rw [sub_toNat _ _ h1, limit_toNat] at h2'
  omega

/-- Mỗi bước (`step ≤ len`) giữ bất biến, và `gpa + step` không quấn vòng. -/
theorem inv_step (gpa len step : QWord) (h : inv gpa len) (hs : step ≤ len) :
    inv (gpa + step) (len - step) ∧ (gpa + step).toNat = gpa.toNat + step.toNat := by
  obtain ⟨h1, h2⟩ := h
  have h1' := BitVec.le_def.mp h1
  rw [limit_toNat] at h1'
  have h2' := BitVec.le_def.mp h2
  rw [sub_toNat _ _ h1, limit_toNat] at h2'
  have hs' : step.toNat ≤ len.toNat := BitVec.le_def.mp hs
  have hg := gpa.isLt; have hl := len.isLt; have hst := step.isLt
  have hadd : (gpa + step).toNat = gpa.toNat + step.toNat := by
    rw [BitVec.toNat_add]; exact Nat.mod_eq_of_lt (by omega)
  have hsub : (len - step).toNat = len.toNat - step.toNat := sub_toNat _ _ hs
  have hle : gpa + step ≤ GPA_LIMIT := BitVec.le_def.mpr (by rw [limit_toNat, hadd]; omega)
  refine ⟨⟨hle, ?_⟩, hadd⟩
  apply BitVec.le_def.mpr
  rw [hsub, sub_toNat _ _ hle, limit_toNat, hadd]
  omega

/-! ## hv_main: `GuestReadable(pa, len)` -/

/-- Dòng 753: sau `(len = 0) or (pa + len < pa) → Exit`, `pa + len` không quấn vòng và `len > 0`. -/
theorem guestReadable_guard (pa len : QWord) (h : ¬ (len = 0 ∨ pa + len < pa)) :
    (pa + len).toNat = pa.toNat + len.toNat ∧ 0 < len.toNat := by
  rw [not_or] at h
  obtain ⟨h0, h1⟩ := h
  have hle : pa.toNat ≤ (pa + len).toNat := by
    have : ¬ (pa + len).toNat < pa.toNat := fun hh => h1 (BitVec.lt_def.mpr hh)
    omega
  have hpos : 0 < len.toNat := by
    rcases Nat.eq_zero_or_pos len.toNat with h | h
    · exfalso; apply h0; apply BitVec.eq_of_toNat_eq; simpa using h
    · exact h
  refine ⟨?_, hpos⟩
  rw [BitVec.toNat_add] at hle ⊢
  have hp := pa.isLt; have hl := len.isLt
  by_cases hlt : pa.toNat + len.toNat < 2 ^ 64
  · exact Nat.mod_eq_of_lt hlt
  · exfalso
    have hge : 2 ^ 64 ≤ pa.toNat + len.toNat := by omega
    have : (pa.toNat + len.toNat) % 2 ^ 64 = pa.toNat + len.toNat - 2 ^ 64 := by omega
    omega

/-- Vòng `while pg < pa + len do ... pg := pg + PAGE`: nếu `pg < 2^48` (Ept_Query đã chặn ≥ 2^48, xem
    `Ept_Query`: `if gpa >= GPA_LIMIT then Exit`) thì `pg + PAGE` không quấn vòng nên vòng không về 0. -/
theorem pageStep_no_wrap (pg : QWord) (h : pg < GPA_LIMIT) :
    pg < pg + PAGE ∧ (pg + PAGE).toNat = pg.toNat + 4096 := by
  have h' := BitVec.lt_def.mp h
  rw [limit_toNat] at h'
  have hp : PAGE.toNat = 4096 := by decide
  have hadd : (pg + PAGE).toNat = pg.toNat + 4096 := by
    rw [BitVec.toNat_add, hp]; exact Nat.mod_eq_of_lt (by omega)
  exact ⟨BitVec.lt_def.mpr (by omega), hadd⟩

/-! ## hypercall 4 / `PrintThreads`: tích `stride * count` -/

/-- `(stride ≥ 8) and (stride ≤ 4096) and (count ≤ 4096)` ⇒ tích không quấn vòng và ≤ 2^24. -/
theorem threadTable_product (stride count : QWord)
    (h2 : stride ≤ 4096) (h3 : count ≤ 4096) :
    (stride * count).toNat = stride.toNat * count.toNat ∧ stride.toNat * count.toNat ≤ 2 ^ 24 := by
  have a : stride.toNat ≤ 4096 := BitVec.le_def.mp h2
  have b : count.toNat ≤ 4096 := BitVec.le_def.mp h3
  have hm : stride.toNat * count.toNat ≤ 4096 * 4096 := Nat.mul_le_mul a b
  refine ⟨?_, by omega⟩
  rw [BitVec.toNat_mul]; apply Nat.mod_eq_of_lt; omega

/-- Truy cập `w` byte ở đầu slot thứ `j < count` nằm TRONG vùng `[base, base + stride*count)` đã được
    `GuestReadable` duyệt, miễn là `w ≤ stride`. (PrintThreads đọc `w = 56` byte mỗi slot: bản cũ chỉ đòi
    `stride ≥ 8` nên điều kiện này SAI — slot cuối đọc tràn tới 48 byte.) -/
theorem threadSlot_inside (stride count j w : Nat) (hw : w ≤ stride) (hj : j < count) :
    j * stride + w ≤ stride * count := by
  have h1 : (j + 1) * stride ≤ count * stride := Nat.mul_le_mul_right stride hj
  have h2 : (j + 1) * stride = j * stride + stride := by rw [Nat.add_mul, Nat.one_mul]
  rw [Nat.mul_comm count stride] at h1
  omega

/-- Phản ví dụ cho điều kiện cũ `stride ≥ 8` khi đọc 56 byte: slot cuối vượt vùng. -/
theorem threadSlot_old_bound_wrong : ∃ stride count j w : Nat,
    8 ≤ stride ∧ w = 56 ∧ j < count ∧ ¬ (j * stride + w ≤ stride * count) :=
  ⟨8, 4, 3, 56, by decide, rfl, by decide, by decide⟩

end Nekko
