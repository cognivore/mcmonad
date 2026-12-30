import Std
import Lean.Data.Json

/- Window numbers after a StackSet edit. Put the focused tile first on each
   screen. Order elsewhere is immaterial to these ownership claims.
   A failed layout (including invalid geometry) is none. A successful layout
   may omit tiles. It has no authority over floats or another screen. -/
namespace Projection

abbrev Window := Nat

structure Screen where
  stack : List Window
  reply : Option (List Window)
  deriving Lean.ToJson

structure Desktop where
  screens : List Screen
  hidden : List Window
  floating : Window → Bool
  native : Window → Bool
  previouslyVisible : Window → Bool
  sticky : Window → Bool
  changed : Bool

def visible (d : Desktop) := d.screens.flatMap Screen.stack

-- The transition checks ownership on the raw stacks by window number.
def Admitted (d : Desktop) := (visible d ++ d.hidden).Nodup

def allowed (d : Desktop) (s : Screen) := s.stack.filter (fun w => !d.floating w)

def tiles (d : Desktop) (s : Screen) : List Window :=
  let stack := allowed d s
  match s.reply with
  | some xs => if xs.Nodup ∧ ∀ w ∈ xs, w ∈ stack then xs else stack.take 1
  | none => stack.take 1

def tiled (d : Desktop) := d.screens.flatMap (tiles d)

-- Order of the ordinary floats is immaterial to ownership. The Haskell
-- implementation visits them in map order and does not sort the screen list.
def ordinary (d : Desktop) :=
  (visible d).filter (fun w => d.floating w && !d.native w)
def restored (d : Desktop) :=
  (visible d).filter (fun w => d.floating w && d.native w && !d.previouslyVisible w)
def untouched (d : Desktop) :=
  (visible d).filter (fun w => d.floating w && d.native w && d.previouslyVisible w)
def frames (d : Desktop) := tiled d ++ ordinary d ++ restored d

def leaving (d : Desktop) := d.hidden.filter (fun w => d.changed && !d.sticky w)
def omitted (d : Desktop) :=
  (visible d).filter (fun w => !d.floating w && !(tiled d).contains w)
def parked (d : Desktop) := leaving d ++ omitted d

private theorem fallback (stack : List Window) :
    (stack.take 1).Nodup ∧ ∀ w ∈ stack.take 1, w ∈ stack := by
  cases stack <;> simp

theorem layout_authority (d : Desktop) (s : Screen) :
    (tiles d s).Nodup ∧ ∀ w ∈ tiles d s, w ∈ allowed d s := by
  unfold tiles
  cases s.reply with
  | none => exact fallback _
  | some xs =>
    dsimp
    split
    · assumption
    · exact fallback _

private theorem owner (d : Desktop) {ss : List Screen} {w : Window}
    (h : w ∈ ss.flatMap (tiles d)) :
    w ∈ ss.flatMap Screen.stack ∧ d.floating w = false := by
  obtain ⟨s, hs, h⟩ := List.mem_flatMap.mp h
  have ha := (layout_authority d s).2 w h
  simp only [allowed, List.mem_filter, Bool.not_eq_true'] at ha
  exact ⟨List.mem_flatMap.mpr ⟨s, hs, ha.1⟩, ha.2⟩

private theorem tiled_once (d : Desktop) (ss : List Screen)
    (h : (ss.flatMap Screen.stack).Nodup) : (ss.flatMap (tiles d)).Nodup := by
  induction ss with
  | nil => simp
  | cons s ss ih =>
    rw [List.flatMap_cons, List.nodup_append] at h ⊢
    refine ⟨(layout_authority d s).1, ih h.2.1, ?_⟩
    intro a ha b hb
    have mem := (List.mem_filter.mp ((layout_authority d s).2 a ha)).1
    exact h.2.2 a mem b (owner d hb).1

-- This single invariant also rules out one window being both framed and
-- parked, and rules out moving a continuously visible native float.
theorem single_owner (d : Desktop) (h : Admitted d) :
    (frames d ++ parked d ++ untouched d).Nodup := by
  obtain ⟨vis, hid, separate⟩ := List.nodup_append.mp h
  have ts : (tiled d).Nodup := tiled_once d d.screens vis
  have owns : ∀ w ∈ tiled d, w ∈ visible d ∧ d.floating w = false := fun _ hw => owner d hw
  have vf (p : Window → Bool) := List.Nodup.sublist (List.filter_sublist (p := p)) vis
  have hf (p : Window → Bool) := List.Nodup.sublist (List.filter_sublist (p := p)) hid
  simp only [frames, parked, ordinary, restored, leaving, omitted, untouched,
    List.nodup_append, vf, hf, ts, true_and, List.mem_append, List.mem_filter,
    Bool.and_eq_true, Bool.not_eq_true']
  grind

-- Precisely which windows have an owner, including omitted Full-layout
-- siblings, sticky windows, and passes without a visibility change.
theorem coverage (d : Desktop) (w : Window) :
    w ∈ frames d ++ parked d ++ untouched d ↔
      w ∈ visible d ∨ (w ∈ d.hidden ∧ d.changed ∧ d.sticky w = false) := by
  have owns : w ∈ tiled d → w ∈ visible d := fun hw => (owner d hw).1
  simp only [frames, parked, ordinary, restored, leaving, omitted, untouched,
    List.mem_append, List.mem_filter, Bool.and_eq_true, Bool.not_eq_true']
  grind

#print axioms layout_authority
#print axioms single_owner
#print axioms coverage

-- Emit observations of these very definitions, for comparison with the real
-- Haskell project function. The theorem above is independent of these bounds.
private def subsets : List Window → List (List Window)
  | [] => [[]]
  | x :: xs =>
    let tail := subsets xs
    tail ++ tail.map (x :: ·)

private structure Example where
  first : Screen
  second : Screen
  hidden : List Window
  floating : List Window
  native : List Window
  previous : List Window
  changed : Bool
  sticky : List Window
  frames : List Window
  parked : List Window
  deriving Lean.ToJson

private def examples (out : IO.FS.Handle) : IO Unit := do
  let displayed := [1, 2, 3]
  let layouts := [none, some [], some [1], some [2], some [1, 2], some [2, 1],
                  some [1, 1], some [3], some [4], some [99]]
  for floating in subsets displayed do
    for native in subsets floating do
      for previous in subsets displayed do
        for changed in [false, true] do
          for sticky in [[], [4]] do
            for stack in [[1, 2], [2, 1]] do
              for reply in layouts do
                let a := Screen.mk stack reply
                let b := Screen.mk [3] (some [3])
                let d : Desktop := ⟨[a, b], [4], floating.contains, native.contains,
                  previous.contains, sticky.contains, changed⟩
                let probe : Example := ⟨a, b, d.hidden, floating, native, previous,
                  changed, sticky, frames d, parked d⟩
                out.putStrLn (Lean.toJson probe).compress

end Projection

def main (args : List String) : IO Unit := do
  match args with
  | [] => pure ()
  | [path] => IO.FS.withFile path .write Projection.examples
  | _ => throw (IO.userError "Expected at most one file for the conformance cases.")
