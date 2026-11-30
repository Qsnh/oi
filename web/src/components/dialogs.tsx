import { Dialog, DialogBackdrop, DialogClose, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/solid/dialog"
import { createSignal } from "solid-js"

/** Confirms a rewind; `onConfirm` gets whether to restore files too. */
export function RewindDialog(props: { open: boolean; onOpenChange: (open: boolean) => void; onConfirm: (files: boolean) => void }) {
  const [files, setFiles] = createSignal(true)
  return (
    <Dialog
      open={props.open}
      onOpenChange={(o) => {
        props.onOpenChange(o)
        if (o) setFiles(true)
      }}
    >
      <DialogBackdrop class="backdrop" />
      <DialogContent class="dialog">
        <DialogTitle render={(p) => <h2 {...p} />}>Edit from here?</DialogTitle>
        <DialogDescription render={(p) => <p {...p} />}>
          The session moves back to before this message, and the message returns to the composer. The later messages stay in
          the session's history as another branch.
        </DialogDescription>
        <label class="check">
          <input type="checkbox" checked={files()} onChange={(e) => setFiles(e.currentTarget.checked)} />
          Also restore the files oi changed since then
        </label>
        <div class="dialog-actions">
          <DialogClose class="btn">Cancel</DialogClose>
          <button
            type="button"
            class="btn btn-solid"
            onClick={() => {
              props.onOpenChange(false)
              props.onConfirm(files())
            }}
          >
            Rewind
          </button>
        </div>
      </DialogContent>
    </Dialog>
  )
}
