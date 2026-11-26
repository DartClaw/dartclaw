  const dartclaw = window.dartclaw = window.dartclaw || {};
  dartclaw.ui = dartclaw.ui || {};
  dartclaw.shell = dartclaw.shell || {};
  const ui = dartclaw.ui;
  const shell = dartclaw.shell;
  let taskEventSource = null;
  let taskElapsedTimer = null;
  let taskDetailRefreshTimer = null;
  let taskControllerGeneration = 0;
  let turnStatusRefreshGeneration = 0;
  const activeTurnStates = new Set(['running', 'waiting', 'stuck', 'cancelling']);
  const tasksApiPath = '/api/tasks';

  function workflowPage() {
    return dartclaw.workflowsControllerApi || {};
  }

  function initTaskSse() {
    if (taskEventSource || !document.querySelector('[data-tasks-enabled]')) return;
    try {
      taskEventSource = new EventSource(`${tasksApiPath}/events`);
    } catch (_) {
      return;
    }

    taskEventSource.onmessage = function(event) {
      try {
        const data = JSON.parse(event.data);

        updateWaitingCount(data.waitingCount);

        if (data.type === 'connected') {
          refreshDisplayedTurnStatus();
          if (Array.isArray(data.projects)) {
            data.projects.forEach((project) => updateProjectStatusBadge(project.id, project.status));
          }
          return;
        }

        if (data.type === 'task_status_changed') {
          if (shouldRefreshTaskContent(data.taskId)) {
            refreshTasksPageContent();
          }
          refreshRunsPageContent();
          return;
        }

        // A run status change: the frame keeps its sidebar-era name, and the open runs list refreshes on it.
        if (data.type === 'workflow_sidebar_update') {
          if (data.runId) {
            refreshRunsPageContent();
          }
          return;
        }

        if (data.type === 'runner_state') {
          if (shouldRefreshTaskContent(data.currentTaskId)) {
            refreshTasksPageContent();
          }
          return;
        }

        if (data.type === 'project_status') {
          updateProjectStatusBadge(data.projectId, data.newStatus);
          return;
        }

        if (data.type === 'task_progress') {
          updateTaskProgress(data);
          return;
        }

        if (data.type === 'turn_wait_state') {
          applyTurnWaitState(data);
        }
      } catch (_) {}
    };

    taskEventSource.onerror = function() {
      // Intentionally empty: EventSource auto-reconnects, and the turn-status
      // snapshot refresh re-fires from the 'connected' event handler above.
    };
  }

  function displayedTurnPanel() {
    return document.querySelector('[data-turn-status-session-id]');
  }

  function refreshDisplayedTurnStatus() {
    const panel = displayedTurnPanel();
    if (!panel) return;
    const sessionId = panel.getAttribute('data-turn-status-session-id');
    if (!sessionId) return;
    const generation = ++turnStatusRefreshGeneration;
    fetch('/api/sessions/' + encodeURIComponent(sessionId) + '/turn-status')
      .then((response) => response.ok ? response.json() : null)
      .then((payload) => {
        const currentPanel = displayedTurnPanel();
        if (
          payload &&
          generation === turnStatusRefreshGeneration &&
          currentPanel?.getAttribute('data-turn-status-session-id') === sessionId
        ) {
          applyTurnWaitState(payload);
        }
      })
      .catch(() => {});
  }

  function applyTurnWaitState(data) {
    const panel = displayedTurnPanel();
    if (!panel || panel.getAttribute('data-turn-status-session-id') !== data.session_id) return;
    const state = data.state || 'idle';
    const hasActiveTurn = activeTurnStates.has(state) && Boolean(data.turn_id);
    panel.hidden = !hasActiveTurn;
    if (!hasActiveTurn) {
      panel.removeAttribute('data-turn-status-turn-id');
    } else {
      panel.setAttribute('data-turn-status-turn-id', data.turn_id);
    }
    // `unknown` is the enum's "nothing observed yet" member, not a reason. The
    // server projection drops it too; writing it here would make the live poll
    // disagree with the first paint.
    const rawReason = data.wait_reason === 'unknown' ? '' : (data.wait_reason || '');
    const reason = rawReason.replace(/_/g, ' ');
    const stateEl = panel.querySelector('[data-turn-status-state]');
    if (stateEl) stateEl.textContent = state.charAt(0).toUpperCase() + state.slice(1);
    const reasonEl = panel.querySelector('[data-turn-status-reason]');
    if (reasonEl) {
      // Same absent treatment the server rendered into this element: canon's
      // .value-absent supplies the dash from an empty span, so writing one here
      // would leave the live update and the first paint disagreeing.
      reasonEl.textContent = reason;
      reasonEl.classList.toggle('value-absent', reason === '');
    }
    setPanelText(panel, '[data-turn-status-waiting]', formatElapsedTimeIso(data.waiting_since));
    setPanelText(panel, '[data-turn-status-stuck]', formatElapsedTimeIso(data.stuck_since));
    setPanelText(panel, '[data-turn-status-timeout]', formatRemainingTimeIso(data.global_timeout_at));
    const button = panel.querySelector('[data-turn-cancel]');
    if (button) {
      button.hidden = !hasActiveTurn || data.can_cancel !== true;
      button.disabled = !hasActiveTurn || data.can_cancel !== true;
      if (hasActiveTurn) {
        button.setAttribute('data-turn-id', data.turn_id);
      } else {
        button.removeAttribute('data-turn-id');
      }
    }
  }

  function setPanelText(panel, selector, value) {
    const el = panel.querySelector(selector);
    if (el) el.textContent = value;
  }

  function formatElapsedTimeIso(value) {
    if (!value) return '';
    const parsed = new Date(value);
    if (Number.isNaN(parsed.getTime())) return '';
    const elapsedMs = Date.now() - parsed.getTime();
    const days = Math.trunc(elapsedMs / 86400000);
    if (days > 30) {
      const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
      const date = parsed.getDate() + ' ' + months[parsed.getMonth()];
      return parsed.getFullYear() === new Date().getFullYear() ? date : date + ' ' + parsed.getFullYear();
    }
    if (days > 0) return days + 'd ago';
    const hours = Math.trunc(elapsedMs / 3600000);
    if (hours > 0) return hours + 'h ago';
    const minutes = Math.trunc(elapsedMs / 60000);
    if (minutes > 0) return minutes + 'm ago';
    return 'just now';
  }

  function formatRemainingTimeIso(value) {
    if (!value) return '';
    const parsed = new Date(value);
    if (Number.isNaN(parsed.getTime())) return '';
    const remainingMs = parsed.getTime() - Date.now();
    if (remainingMs < 0) return '';
    const days = Math.trunc(remainingMs / 86400000);
    if (days > 0) return 'in ' + days + 'd';
    const hours = Math.trunc(remainingMs / 3600000);
    if (hours > 0) return 'in ' + hours + 'h';
    const minutes = Math.trunc(remainingMs / 60000);
    return minutes > 0 ? 'in ' + minutes + 'm' : 'in under a minute';
  }

  function initTurnCancelActions() {
    document.querySelectorAll('[data-turn-cancel]').forEach((button) => {
      if (button.dataset.turnCancelInit) return;
      button.dataset.turnCancelInit = '1';
      button.addEventListener('click', async () => {
        const sessionId = button.getAttribute('data-session-id');
        const turnId = button.getAttribute('data-turn-id');
        if (!sessionId || !turnId || button.disabled) return;
        button.disabled = true;
        try {
          await fetch(
            '/api/sessions/' + encodeURIComponent(sessionId) + '/turns/' + encodeURIComponent(turnId) + '/cancel',
            {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: '{"reason":"operator_cancel"}',
            },
          );
          refreshDisplayedTurnStatus();
        } catch (_) {
          button.disabled = false;
        }
      });
    });
  }

  function updateTaskProgress(data) {
    const taskId = data.taskId;

    const activityEl = document.getElementById('task-activity-text-' + taskId);
    if (activityEl && data.currentActivity) {
      activityEl.textContent = data.currentActivity;
    }

    const wrapper = document.getElementById('task-meter-wrapper-' + taskId);
    if (wrapper) {
      if (data.tokenBudget != null && data.tokenBudget > 0) {
        const pct = Math.min(Math.max(data.progress || 0, 0), 100);
        const fillEl = ensureMeter(wrapper, taskId);
        fillEl.style.width = pct + '%';
        fillEl.setAttribute('aria-valuenow', pct);
      } else {
        showScanBar(wrapper);
      }
    }

    const labelEl = document.getElementById('task-meter-label-' + taskId);
    if (labelEl) {
      if (data.tokenBudget != null && data.tokenBudget > 0) {
        labelEl.textContent = formatTokenCount(data.tokensUsed) +
          ' / ' + formatTokenCount(data.tokenBudget) +
          ' tokens (' + (data.progress || 0) + '%)';
      } else {
        labelEl.textContent = formatTokenCount(data.tokensUsed) + ' tokens used';
      }
    }

    const section = document.getElementById('task-feedback-section');
    if (section) section.style.display = '';

    if (data.isComplete) {
      const activityIndicator = document.getElementById('task-activity-' + taskId);
      if (activityIndicator) activityIndicator.style.display = 'none';
    }
  }

  function ensureMeter(container, taskId) {
    let meter = container.querySelector('.meter');
    if (!meter) {
      meter = document.createElement('div');
      meter.className = 'meter';
      const scanBar = container.querySelector('.scan-bar');
      if (scanBar) {
        scanBar.replaceWith(meter);
      } else {
        container.appendChild(meter);
      }
    }
    let fill = meter.querySelector('.meter-fill');
    if (!fill) {
      fill = document.createElement('div');
      fill.className = 'meter-fill';
      if (taskId) {
        fill.setAttribute('role', 'progressbar');
        fill.setAttribute('aria-valuemin', '0');
        fill.setAttribute('aria-valuemax', '100');
      }
      meter.appendChild(fill);
    }
    return fill;
  }

  function showScanBar(container) {
    if (container.querySelector('.scan-bar')) return;
    const scanBar = document.createElement('div');
    scanBar.className = 'scan-bar';
    const meter = container.querySelector('.meter');
    if (meter) {
      meter.replaceWith(scanBar);
    } else {
      container.appendChild(scanBar);
    }
  }

  function formatTokenCount(value) {
    if (value == null) return '0';
    return value.toLocaleString();
  }

  function currentTaskDetailId() {
    const detailPage = document.querySelector('.task-detail-page');
    return detailPage ? detailPage.getAttribute('data-task-id') : null;
  }

  function shouldRefreshTaskContent(taskId) {
    return Boolean(document.getElementById('tasks-content')) || currentTaskDetailId() === taskId;
  }

  // The Work group's Waiting on you count, hidden at 0. A frame without the field leaves it as it is.
  function updateWaitingCount(count) {
    if (typeof count !== 'number') return;
    const badge = document.querySelector('[data-waiting-count]');
    if (!badge) return;
    badge.textContent = String(count);
    badge.hidden = count <= 0;
  }

  function initTaskElapsedTimers() {
    const timers = document.querySelectorAll('.task-elapsed[data-started-at]');
    if (!timers.length) {
      if (taskElapsedTimer) {
        clearInterval(taskElapsedTimer);
        taskElapsedTimer = null;
      }
      return;
    }

    refreshTaskElapsedTimes();
    if (taskElapsedTimer) return;
    taskElapsedTimer = setInterval(refreshTaskElapsedTimes, 1000);
  }

  function initTaskDetailRefresh() {
    const detailPage = document.querySelector('.task-detail-page');
    if (!detailPage) {
      if (taskDetailRefreshTimer) {
        clearInterval(taskDetailRefreshTimer);
        taskDetailRefreshTimer = null;
      }
      return;
    }

    const statusText = detailPage
      .querySelector('.task-meta-card .status-badge')
      ?.textContent
      ?.trim()
      .toLowerCase();
    const shouldPoll = statusText === 'queued' || statusText === 'running';
    if (!shouldPoll) {
      if (taskDetailRefreshTimer) {
        clearInterval(taskDetailRefreshTimer);
        taskDetailRefreshTimer = null;
      }
      return;
    }

    if (taskDetailRefreshTimer) return;

    taskDetailRefreshTimer = setInterval(async () => {
      if (!document.querySelector('.task-detail-page')) {
        clearInterval(taskDetailRefreshTimer);
        taskDetailRefreshTimer = null;
        return;
      }

      await refreshTasksPageContent();

      const nextStatus = document
        .querySelector('.task-detail-page .task-meta-card .status-badge')
        ?.textContent
        ?.trim()
        .toLowerCase();
      if (nextStatus !== 'queued' && nextStatus !== 'running') {
        clearInterval(taskDetailRefreshTimer);
        taskDetailRefreshTimer = null;
      }
    }, 2000);
  }

  function refreshTaskElapsedTimes() {
    document.querySelectorAll('.task-elapsed[data-started-at]').forEach((el) => {
      const started = el.getAttribute('data-started-at');
      if (!started) return;
      const diff = Math.floor((Date.now() - new Date(started).getTime()) / 1000);
      if (diff < 0) {
        el.textContent = '--:--';
        return;
      }
      const m = Math.floor(diff / 60);
      const s = diff % 60;
      el.textContent = m + 'm ' + String(s).padStart(2, '0') + 's';
    });
  }

  function refreshTasksPageContent() {
    return refreshPageContent('tasks-content');
  }

  function refreshRunsPageContent() {
    if (!document.getElementById('runs-content')) return Promise.resolve();
    return refreshPageContent('runs-content');
  }

  // Re-fetches the current URL and replaces the element with [contentId]. HX-Target names it, so a page that
  // serves that element as a fragment can answer with it alone.
  async function refreshPageContent(contentId) {
    try {
      const response = await fetch(window.location.pathname + window.location.search, {
        headers: { 'HX-Request': 'true', 'HX-Target': `#${contentId}` },
      });
      if (!response.ok) return;

      const html = await response.text();
      const parsed = new DOMParser().parseFromString(html, 'text/html');
      const nextContent = parsed.getElementById(contentId);
      const currentContent = document.getElementById(contentId);
      if (!nextContent || !currentContent) return;

      currentContent.replaceWith(nextContent);
      htmx.process(nextContent);
      reinitializeTaskUi();
      if (typeof shell.renderMarkdown === 'function') {
        shell.renderMarkdown();
      }
    } catch (_) {}
  }

  function initTaskListControls() {
    ui.initCustomSelects(document);
  }

  function updateProjectStatusBadge(projectId, newStatus) {
    const card = document.querySelector('[data-project-id="' + projectId + '"]');
    if (!card) return;

    const badge = card.querySelector('.status-badge');
    if (badge) {
      const classMap = {
        ready: 'status-badge-success',
        cloning: 'status-badge-info',
        error: 'status-badge-error',
        stale: 'status-badge-warning',
      };
      badge.className = 'status-badge ' + (classMap[newStatus] || '');
      badge.textContent = newStatus.charAt(0).toUpperCase() + newStatus.slice(1);
    }

    const errorBanner = card.querySelector('[data-project-error]');
    if (newStatus === 'ready' && errorBanner) {
      errorBanner.style.display = 'none';
    } else if (newStatus !== 'ready' && newStatus !== 'cloning' && errorBanner) {
      errorBanner.style.display = '';
    }
  }

  function reinitializeTaskUi() {
    initTaskElapsedTimers();
    initTaskListControls();
    initTurnCancelActions();
    if (typeof workflowPage().onLoad === 'function') {
      workflowPage().onLoad();
    }
    initTaskDetailRefresh();
  }

  function cleanupTaskController() {
    if (taskEventSource) {
      taskEventSource.close();
      taskEventSource = null;
    }
    if (taskElapsedTimer) {
      clearInterval(taskElapsedTimer);
      taskElapsedTimer = null;
    }
    if (taskDetailRefreshTimer) {
      clearInterval(taskDetailRefreshTimer);
      taskDetailRefreshTimer = null;
    }
  }

  const tasksControllerApi = {
    onLoad() {
      initTaskSse();
      reinitializeTaskUi();
    },
    onBeforeSwap: cleanupTaskController,
  };

  dartclaw.tasksControllerApi = tasksControllerApi;

export default class DcTasksController extends Stimulus.Controller {
  connect() {
    this.taskControllerGeneration = ++taskControllerGeneration;
    // The rail's Work group hosts the stream on every page, so its count stays current where no page content
    // controller runs; it has no page content to initialise.
    if (this.element && this.element.matches('[data-work-nav]')) {
      initTaskSse();
      return;
    }
    tasksControllerApi.onLoad();
  }

  disconnect() {
    if (this.taskControllerGeneration !== taskControllerGeneration) return;
    tasksControllerApi.onBeforeSwap();
  }
}
