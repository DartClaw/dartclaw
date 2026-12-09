export default class DcImprovementsController extends Stimulus.Controller {
  /// Copies the issue draft's body from the card whose Copy button was pressed. The body is read from the rendered
  /// draft text, which the server escaped, so the clipboard gets the stored text and never markup.
  copy(event) {
    const draft = event.currentTarget?.closest?.('.improvements-draft');
    const text = draft?.querySelector('[data-dc-improvements-target="body"]')?.textContent;
    const clipboard = globalThis.navigator?.clipboard;
    if (text == null || typeof clipboard?.writeText !== 'function') return;
    clipboard.writeText(text).catch(() => {});
  }
}
