/-!
# hv_main: `GuestReadable(pa, len)` đúng nghĩa là "mọi byte của [pa, pa+len) đọc được an toàn"

Mô hình số tự nhiên (không quấn vòng đã được chứng minh ở Bounds.lean: sau guard dòng 753).
`ok p` = vị từ `Ept_Query(p) ∧ R ∧ mt = WB` cho trang có địa chỉ gốc `p`.
-/

namespace Nekko.GuestRead

def pageOf (x : Nat) : Nat := 4096 * (x / 4096)

/-- Vòng `pg := pa and not 0xFFF; while pg < pa+len do check pg; pg += 4096` thăm trang thứ k ở `pageOf pa + 4096*k`. -/
theorem pages_cover (pa len x : Nat) (h1 : pa ≤ x) (h2 : x < pa + len) :
    ∃ k, pageOf pa + 4096 * k = pageOf x ∧ pageOf pa + 4096 * k < pa + len := by
  refine ⟨x / 4096 - pa / 4096, ?_, ?_⟩ <;> unfold pageOf <;> omega

/-- Nếu mọi trang mà vòng thăm đều thoả `ok` thì trang chứa MỌI byte của vùng đều thoả `ok`. -/
theorem all_bytes_ok (ok : Nat → Prop) (pa len : Nat)
    (hloop : ∀ k, pageOf pa + 4096 * k < pa + len → ok (pageOf pa + 4096 * k)) :
    ∀ x, pa ≤ x → x < pa + len → ok (pageOf x) := by
  intro x h1 h2
  obtain ⟨k, hk, hlt⟩ := pages_cover pa len x h1 h2
  rw [← hk]; exact hloop k hlt

/-- Phép thử chồng lấn của HV (dòng 754): `(pa < e) ∧ (pa+len > b)` → thoát (từ chối).
    Nếu phép thử KHÔNG báo chồng lấn thì không byte nào của vùng nằm trong [b, e). -/
theorem no_overlap_sound (pa len b e : Nat) (h : ¬ (pa < e ∧ pa + len > b)) :
    ∀ x, pa ≤ x → x < pa + len → ¬ (b ≤ x ∧ x < e) := by
  intro x h1 h2 ⟨h3, h4⟩
  exact h ⟨by omega, by omega⟩

/-- Và ngược lại (không từ chối thừa đối với vùng không rỗng): chồng lấn thật ⇒ phép thử báo chồng lấn. -/
theorem overlap_complete (pa len b e : Nat) (x : Nat) (h1 : pa ≤ x) (h2 : x < pa + len)
    (h3 : b ≤ x) (h4 : x < e) : pa < e ∧ pa + len > b := by
  constructor <;> omega

/-- Kết luận cho `GuestReadable = True`: mọi byte đọc được (EPT) và không thuộc vùng HV nào trong hai vùng. -/
theorem guestReadable_sound (ok : Nat → Prop) (pa len ab ae ib ie : Nat)
    (hc1 : ¬ (pa < ae ∧ pa + len > ab)) (hc2 : ¬ (pa < ie ∧ pa + len > ib))
    (hloop : ∀ k, pageOf pa + 4096 * k < pa + len → ok (pageOf pa + 4096 * k)) :
    ∀ x, pa ≤ x → x < pa + len →
      ok (pageOf x) ∧ ¬ (ab ≤ x ∧ x < ae) ∧ ¬ (ib ≤ x ∧ x < ie) :=
  fun x h1 h2 => ⟨all_bytes_ok ok pa len hloop x h1 h2, no_overlap_sound pa len ab ae hc1 x h1 h2,
    no_overlap_sound pa len ib ie hc2 x h1 h2⟩

end Nekko.GuestRead
