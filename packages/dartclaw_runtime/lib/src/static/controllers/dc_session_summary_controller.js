const encoded = encodeURIComponent;
const unavailable = 'That summary or source is no longer available.';
const titleCase = (label) => label.replaceAll('_', ' ').replace(/^./, c => c.toUpperCase());

function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  if (className) node.className = className;
  return node;
}

function button(label, action, className = 'btn btn-ghost') {
  const node = element('button', label, className);
  node.type = 'button';
  node.addEventListener('click', action);
  return node;
}

export default class DcSessionSummaryController extends Stimulus.Controller {
  static values = { session: String, review: String, summary: String, corpus: String };
  static targets = ['trigger', 'dialog', 'title', 'body', 'footer', 'unavailable'];

  get base() { return '/api/sessions/' + encoded(this.sessionValue); }

  connect() {
    if (this.hasUnavailableTarget) this.unavailableTarget.focus();
    else if (this.hasReviewValue) this.openReview(null, this.reviewValue);
    else if (this.hasSummaryValue) this.returnToSummary(this.summaryValue);
  }

  disconnect() { this.pending?.abort(); }

  closed() {
    if (this.dialogTarget.open) return;
    this.pending?.abort();
    this.dialogTarget.removeAttribute('hx-history');
    this.bodyTarget.replaceChildren();
    this.showActions();
    this.triggerTarget.focus();
  }

  async prepare() {
    if (this.hasDialogTarget) {
      this.dialogTarget.setAttribute('hx-history', 'false');
      if (!this.dialogTarget.open) this.dialogTarget.showModal();
    }
    const result = await this.request(this.base + '/summary', 'Preparing session summary…', { method: 'POST' });
    if (!result) return;
    if (result.summary) {
      this.renderSummary(result.summary);
    } else if (result.status === 'empty') {
      this.notice('No completed exchanges to review.');
    } else if (result.status === 'reviewLimit') {
      this.notice('This conversation has reached its private review limit. Reject an unwanted proposal in Memory → Reviews or start a new conversation.');
    } else {
      this.notice(result.status === 'failed' ? 'Session summary failed.' : 'Session summary is unavailable.');
      this.bodyTarget.append(button('Retry session summary', () => this.prepare(), 'btn btn-primary'));
    }
  }

  async request(url, loading, options, failure = unavailable) {
    this.pending?.abort();
    const controller = new AbortController();
    this.pending = controller;
    this.notice(loading);
    let response;
    try {
      response = await fetch(url, { cache: 'no-store', ...options, signal: controller.signal });
      const result = await response.json();
      const decision = options?.method === 'POST' && result.status && (response.status < 500 || result.status === 'outcomeUnknown');
      if (!response.ok && !decision) throw new Error('Summary request failed');
      const visible = !this.hasDialogTarget || this.dialogTarget.open;
      return this.pending === controller && visible ? result : null;
    } catch (error) {
      if (this.pending === controller && error.name !== 'AbortError') {
        if (typeof failure === 'function') failure(response);
        else this.notice(failure);
      }
      return null;
    }
  }

  notice(message) {
    this.titleTarget.textContent = 'Session summary';
    const node = element('p', message, 'well');
    node.setAttribute('role', 'status');
    node.tabIndex = -1;
    this.bodyTarget.replaceChildren(node);
    this.showActions();
    node.focus();
  }

  showActions(controls) {
    this.footerTarget.replaceChildren(...(controls ? [controls] : []));
    this.footerTarget.hidden = !controls;
  }

  coverage(summary) {
    const audience = summary.audience === 'owner' ? 'Owner only' : summary.audience;
    const coverage = element('section', null, 'well stack');
    coverage.append(
      element('h3', 'Coverage', 't-label'),
      element('p', audience + ' · Completed exchanges ' + summary.first + '–' + summary.last),
    );
    if (summary.earlier) coverage.append(element('p', 'Earlier context · ' + summary.earlier_positions.join(', '), 'muted'));
    for (const [side, count] of [['Earlier', summary.skipped_before], ['Later', summary.skipped_after]]) {
      if (count !== 0) coverage.append(element('p', side + ' exchanges outside the review · ' + (count ?? 'Unknown'), 'muted'));
    }
    if (summary.incomplete) coverage.append(element('p', 'Some exchanges or original text were outside the reviewed range.', 'muted'));
    return coverage;
  }

  handoffNotes(summary, reopen, prefix = '') {
    const notes = element('section', null, 'stack');
    notes.append(element('h3', 'Handoff notes', 't-heading'));
    if (!summary.findings.length) notes.append(element('p', 'No findings in the reviewed material.'));
    summary.findings.forEach((finding, findingIndex) => {
      const section = element('article', null, 'well stack');
      section.append(element('h4', titleCase(finding.kind), 't-label'), element('p', finding.text));
      const sources = element('p', null, 'cluster');
      finding.sources.forEach((id, index) => {
        const key = prefix + findingIndex + '-' + index;
        const path = '/summary/' + encoded(summary.id) + '/sources/' + encoded(id);
        const showSource = button('Open original ' + (index + 1),
          () => this.openOriginal(path, 'Back to handoff notes', () => reopen(key)));
        showSource.setAttribute('aria-label', showSource.textContent + ' for finding ' + (findingIndex + 1) + ', ' + titleCase(finding.kind));
        showSource.dataset.citationKey = key;
        sources.append(showSource);
      });
      section.append(sources);
      notes.append(section);
    });
    return notes;
  }

  renderSummary(summary, focusKey) {
    this.titleTarget.textContent = 'Session summary';
    this.bodyTarget.replaceChildren(
      this.coverage(summary),
      this.handoffNotes(summary, key => this.returnToSummary(summary.id, key)),
    );
    if (summary.review_id) {
      const review = element('section', null, 'well stack');
      const openReview = button('Review memory change set', () => this.openReview(summary.id, summary.review_id), 'btn btn-primary');
      openReview.dataset.citationKey = 'review';
      openReview.dataset.reviewId = summary.review_id;
      review.append(element('h3', 'Personal memory', 't-heading'), openReview);
      this.bodyTarget.append(review);
    }
    const focus = [...this.bodyTarget.querySelectorAll('[data-citation-key]')].find(node => node.dataset.citationKey === focusKey);
    if (!this.hasDialogTarget) this.showActions(this.backControls(null));
    (focus ?? this.titleTarget).focus();
  }

  async returnToSummary(id, focusKey) {
    const summary = await this.request(this.base + '/summary/' + encoded(id), 'Opening session summary…');
    if (summary) this.renderSummary(summary, focusKey);
  }

  async openOriginal(path, backLabel, back, offset) {
    const url = this.base + path + (offset == null ? '' : '?offset=' + encoded(offset));
    const source = await this.request(url, 'Opening original…');
    if (!source) return;
    this.titleTarget.textContent = 'Original message';
    const detail = element('article', null, 'well stack');
    detail.dataset.originalMessageId = source.message_id;
    const when = new Date(source.created_at).toLocaleString(undefined, {
      year: 'numeric', month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', timeZoneName: 'short',
    });
    detail.append(
      element('h3', (source.sender_display_name || source.sender_id || titleCase(source.role)) + ' · ' + when, 't-label'),
    );
    if (source.offset > 0) detail.append(element('p', 'Excerpt from later in the original.', 'muted'));
    detail.append(element('p', source.text, 'session-summary-original'));
    const controls = element('div', null, 'cluster');
    controls.append(button(backLabel, back));
    if (source.offset > 0) controls.append(button('Start of original', () => this.openOriginal(path, backLabel, back, 0)));
    if (source.next_offset != null) {
      controls.append(button('Read more', () => this.openOriginal(path, backLabel, back, source.next_offset)));
    }
    this.bodyTarget.replaceChildren(detail);
    this.showActions(controls);
    this.titleTarget.focus();
  }

  async openReview(summaryId, reviewId, focusKey, failure = 'Review unavailable') {
    const review = await this.request(this.base + '/private-reviews/' + encoded(reviewId), 'Opening private change set…',
      undefined, failure);
    if (!review) return;
    this.titleTarget.textContent = 'Private memory change set';
    const audience = review.principal === 'owner' ? 'Owner only' : review.principal;
    const detail = element('section', null, 'stack');
    detail.dataset.reviewId = review.id;
    const source = element('a', review.source_title);
    source.href = '/sessions/' + encoded(this.sessionValue);
    detail.append(source, element('p', audience + ' · Base revision ' + review.base_revision, 'well'));
    if (review.summary) detail.append(this.coverage(review.summary));
    review.changes.forEach((change, changeIndex) => {
      const item = element('article', null, 'well stack');
      item.append(element('h3', change.summary, 't-heading'));
      const values = element('dl', null, 'session-summary-values');
      for (const [label, value] of [['Current value', change.before || 'No current entry'], ['Proposed value', change.after], ['Reason', change.reason]]) {
        const field = element('div');
        field.append(element('dt', label), element('dd', value));
        values.append(field);
      }
      item.append(values);
      const citations = element('p', null, 'cluster');
      change.sources.forEach((id, index) => {
        const key = changeIndex + '-' + index;
        const path = '/private-reviews/' + encoded(reviewId) + '/sources/' + encoded(id);
        const open = button('Open original ' + (index + 1),
          () => this.openOriginal(path, 'Back to change set', () => this.openReview(summaryId, reviewId, key)));
        open.setAttribute('aria-label', open.textContent + ' for change ' + (changeIndex + 1));
        open.dataset.citationKey = key;
        citations.append(open);
      });
      item.append(citations);
      detail.append(item);
    });
    if (review.summary) {
      detail.append(this.handoffNotes(review.summary, key => this.openReview(summaryId, reviewId, key), 'note-'));
    }
    const controls = this.backControls(summaryId);
    this.reviewActions(review, summaryId, detail, controls);
    this.bodyTarget.replaceChildren(detail);
    this.showActions(controls);
    const focus = [...this.element.querySelectorAll('[data-citation-key]')].find(node => node.dataset.citationKey === focusKey);
    (focus ?? detail.querySelector('[data-review-notice]') ?? this.titleTarget).focus();
  }

  backControls(summaryId) {
    const controls = element('div', null, 'cluster');
    if (summaryId) {
      controls.append(button('Back to summary', () => this.returnToSummary(summaryId, 'review')));
    } else {
      const original = element('a', 'Open conversation', 'btn btn-ghost');
      original.href = '/sessions/' + encoded(this.sessionValue);
      controls.append(original);
    }
    return controls;
  }

  reviewActions(review, summaryId, detail, controls) {
    const act = (action) => this.decide(review, summaryId, action);
    switch (review.status) {
      case 'saved': {
        const receipt = review.receipt;
        detail.prepend(element('p', 'Memory saved at revision ' + receipt.committed_revision +
          '. One proposal, one approval, ' + receipt.effective_changes + ' effective changes.', 'well'));
        const projection = element('p', review.search_current ? 'Search index is current.' : 'Search is catching up.', 'well');
        projection.setAttribute('role', 'status');
        detail.prepend(projection);
        if (!review.search_current) controls.append(button('Check search status', () => this.openReview(summaryId, review.id)));
        if (this.hasCorpusValue) {
          const reverse = button('Review reversal', () => this.openReversal(review));
          reverse.dataset.citationKey = 'reversal';
          controls.append(reverse);
        }
        break;
      }
      case 'outcomeUnknown':
        this.blockingNotice(detail, 'The approval outcome is unresolved.');
        controls.append(this.approvalCheck(review, summaryId));
        break;
      case 'baseChanged':
      case 'sourceChanged':
        this.blockingNotice(detail, (review.status === 'baseChanged'
          ? 'The selected memory corpus changed. '
          : 'The reviewed conversation range changed or could not be verified. ') + (review.archived
          ? 'Open the archived conversation and resume it, then prepare a fresh review.'
          : review.status === 'baseChanged'
            ? 'Prepare a fresh review against its current revision.'
            : 'Prepare a fresh review.'));
        if (!review.archived) controls.append(button('Prepare fresh review', () => this.prepare(), 'btn btn-primary'));
        break;
      case 'pending': {
        const approve = button('Approve entire set', () => act('approve'), 'btn btn-primary');
        const reject = button('Reject set', () => {
          controls.replaceChildren(
            element('span', 'Reject all proposed changes?'),
            button('Confirm rejection', () => act('reject'), 'btn btn-danger'),
            button('Keep review', () => {
              controls.replaceChildren(...this.backControls(summaryId).childNodes, approve, reject);
              reject.focus();
            }),
          );
          controls.querySelector('button').focus();
        });
        controls.append(approve, reject);
        break;
      }
    }
  }

  blockingNotice(detail, message) {
    const notice = element('p', message, 'well');
    notice.dataset.reviewNotice = '';
    notice.setAttribute('role', 'status');
    notice.tabIndex = -1;
    detail.prepend(notice);
  }

  async openReversal(review, decision) {
    const path = '/memory/reviews/reversal?' + new URLSearchParams({
      corpus: this.corpusValue, source: this.sessionValue, review: review.id,
    });
    const result = await this.request(path, 'Checking the reversal…', decision == null ? undefined : {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ decision }),
    }, response => {
      if (decision == null || (response?.status >= 400 && response.status < 500)) {
        this.notice('Review unavailable');
      } else {
        this.showReversalOutcomeUnknown(review);
      }
    });
    if (!result) return;

    const controls = element('div', null, 'cluster');
    const back = () => this.openReview(null, review.id, 'reversal');
    const backButton = () => button('Back to applied review', back);
    this.titleTarget.textContent = 'Reversal preview';
    switch (result.status) {
      case 'preview': {
        const scope = result.audience === 'owner' ? 'Owner only' : result.audience;
        this.bodyTarget.replaceChildren(
          element('p', scope + ' · Collection revision ' + result.base_revision, 'well'),
          this.reversalValues(result.changes),
        );
        controls.append(button('Cancel', back),
          button('Confirm reversal', () => this.openReversal(review, result.decision), 'btn btn-danger-fill'));
        break;
      }
      case 'blocked':
        this.titleTarget.textContent = 'Reversal blocked';
        this.bodyTarget.replaceChildren(element('p',
          'The corpus or an affected entry changed. No entries were changed.', 'well'));
        if (result.changes?.length) {
          controls.append(button('Inspect current entries', () => {
            this.titleTarget.textContent = 'Current entries';
            this.bodyTarget.replaceChildren(
              element('p', 'Collection revision ' + result.base_revision, 'well'),
              this.reversalValues(result.changes, true),
            );
            const actions = element('div', null, 'cluster');
            actions.append(backButton());
            this.showActions(actions);
            this.titleTarget.focus();
          }, 'btn btn-primary'));
        }
        controls.append(backButton());
        break;
      case 'reversed': {
        this.titleTarget.textContent = 'Memory changes reversed';
        const receipt = result.receipt;
        const projection = element('p', result.search_current ? 'Search index is current.' : 'Search is catching up.', 'well');
        projection.setAttribute('role', 'status');
        const changes = receipt.effective_changes === 1 ? ' change' : ' changes';
        this.bodyTarget.replaceChildren(element('p',
          receipt.effective_changes + changes + ' reversed at revision ' + receipt.committed_revision + '. ' +
          receipt.restored_entries + ' restored, ' + receipt.removed_entries + ' removed.', 'well'), projection);
        if (!result.search_current) controls.append(button('Check search status', () => this.openReversal(review)));
        const overview = element('a', 'Open Memory Overview', 'btn btn-ghost');
        overview.href = '/memory?' + new URLSearchParams({ corpus: this.corpusValue });
        controls.append(overview, backButton());
        break;
      }
      case 'outcomeUnknown':
        this.showReversalOutcomeUnknown(review);
        return;
      default:
        this.notice('Review unavailable');
        return;
    }
    this.showActions(controls);
    this.titleTarget.focus();
  }

  showReversalOutcomeUnknown(review) {
    this.titleTarget.textContent = 'Reversal outcome unresolved';
    this.bodyTarget.replaceChildren(element('p', 'Check the same reversal for a saved outcome.', 'well'));
    const controls = element('div', null, 'cluster');
    controls.append(button('Check reversal outcome', () => this.openReversal(review), 'btn btn-primary'));
    this.showActions(controls);
    this.titleTarget.focus();
  }

  reversalValues(changes, currentOnly = false) {
    const section = element('section', null, 'stack');
    for (const change of changes) {
      const item = element('article', null, 'well stack');
      item.append(element('h3', change.topic, 't-heading'));
      const values = element('dl', null, 'session-summary-values');
      const fields = [['Current value', change.current]];
      if (!currentOnly) fields.push(change.restore == null ? ['Remove', 'No entry'] : ['Restore', change.restore]);
      for (const [label, value] of fields) {
        const field = element('div');
        field.append(element('dt', label), element('dd', value));
        values.append(field);
      }
      item.append(values);
      section.append(item);
    }
    return section;
  }

  approvalCheck(review, summaryId) {
    return button('Check approval outcome', () => this.decide(review, summaryId, 'check'), 'btn btn-primary');
  }

  async decide(review, summaryId, action) {
    let path = this.base + '/private-reviews/' + encoded(review.id) + '/decision';
    if (this.hasCorpusValue) {
      path = '/memory/reviews/decision?' + new URLSearchParams({
        corpus: this.corpusValue, source: this.sessionValue, review: review.id,
      });
    }
    const unresolved = () => {
      this.notice('The approval outcome is unresolved.');
      const controls = this.backControls(summaryId);
      controls.append(this.approvalCheck(review, summaryId));
      this.showActions(controls);
    };
    const failure = response => {
      if (action === 'reject' || (response?.status >= 400 && response.status < 500)) {
        this.notice('Review unavailable');
      } else {
        unresolved();
      }
    };
    const result = await this.request(path, 'Checking the review…', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ action, decision: review.decision }),
    }, failure);
    if (!result) return;
    if (result.status === 'rejected') {
      this.notice('Review rejected. Memory is unchanged.');
      this.showActions(this.backControls(summaryId));
    } else if (result.status === 'unavailable') {
      this.notice('Review unavailable');
    } else if (result.status === 'invalid') {
      this.notice('Review changed. Open the current review before trying again.');
      this.showActions(this.backControls(summaryId));
    } else if (result.status === 'outcomeUnknown') {
      unresolved();
    } else {
      this.openReview(summaryId, review.id, undefined, failure);
    }
  }
}
