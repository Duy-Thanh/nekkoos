/-!
# Khởi động lõi phụ (WakeAps): chỉ số lõi không được trùng giữa các lõi CÓ THỂ chạy

Mỗi lõi phụ có kết quả khi BSP chờ xong:
* `ok`      : trạng thái 3, đã vào guest;
* `dead`    : tự báo hỏng (trạng thái 2) và dừng hẳn, không bao giờ chạy lại;
* `timeout` : BSP hết giờ chờ, nhưng lõi đó VẪN CÓ THỂ đang tới (INIT/SIPI đã gửi) và chạy sau.

Một lõi "có thể chạy" là lõi có kết quả ≠ dead. Hai lõi có thể chạy mà dùng cùng chỉ số thì dùng chung stack, VMCS và dữ liệu lõi.
-/

namespace Nekko.ApBoot

inductive Outcome | ok | dead | timeout
  deriving DecidableEq

/-- Chính sách CŨ: chỉ tăng chỉ số khi thành công (hết giờ cũng dùng lại chỉ số). -/
def assignOld : Nat → List Outcome → List (Outcome × Nat)
  | _, [] => []
  | n, o :: rest => (o, n) :: assignOld (if o = .ok then n + 1 else n) rest

/-- Chính sách MỚI: chỉ dùng lại chỉ số khi lõi đã tự dừng (`dead`); `ok` và `timeout` đều tiêu thụ chỉ số. -/
def assignNew : Nat → List Outcome → List (Outcome × Nat)
  | _, [] => []
  | n, o :: rest => (o, n) :: assignNew (if o = .dead then n else n + 1) rest

/-- Phản ví dụ chính sách cũ: lõi A hết giờ (nhưng đến muộn), lõi B thành công: cả hai có chỉ số 1. -/
theorem old_policy_collides :
    assignOld 1 [.timeout, .ok] = [(.timeout, 1), (.ok, 1)] := by decide

theorem assignNew_ge (l : List Outcome) : ∀ (m : Nat) (x : Outcome × Nat), x ∈ assignNew m l → m ≤ x.2 := by
  induction l with
  | nil => intro m x hx; simp [assignNew] at hx
  | cons o rest ih =>
    intro m x hx
    simp only [assignNew, List.mem_cons] at hx
    rcases hx with rfl | hx
    · exact Nat.le_refl _
    · have := ih (if o = .dead then m else m + 1) x hx
      split at this <;> omega

/-- Với chính sách mới: lõi đứng trước có kết quả ≠ dead thì chỉ số NHỎ HƠN mọi lõi đứng sau (nên khác nhau). -/
theorem assignNew_distinct (l : List Outcome) (n : Nat) :
    List.Pairwise (fun a b : Outcome × Nat => a.1 ≠ .dead → a.2 < b.2) (assignNew n l) := by
  induction l generalizing n with
  | nil => simp [assignNew]
  | cons o rest ih =>
    simp only [assignNew, List.pairwise_cons]
    refine ⟨?_, ih _⟩
    intro b hb ho
    have := assignNew_ge rest (if o = .dead then n else n + 1) b hb
    simp [ho] at this
    simpa using Nat.lt_of_lt_of_le (Nat.lt_succ_self n) this

/-- Kiểm danh tính trong trampoline: lõi có APIC ID `self` chỉ tiếp tục nếu hộp thư dành cho đúng `self`. -/
def passes (self target : Nat) : Bool := self == target

/-- Hộp thư ghi cho lõi `t` chứa chỉ số `idxFor t` (BSP ghi theo mục tiêu). Lõi đi qua kiểm danh tính luôn dùng chỉ số của CHÍNH NÓ,
    kể cả khi tới muộn và hộp thư đã bị ghi cho lõi khác. -/
theorem passing_core_uses_own_idx (idxFor : Nat → Nat) (self t : Nat) (h : passes self t = true) :
    idxFor t = idxFor self := by
  simp [passes] at h; rw [h]

end Nekko.ApBoot
