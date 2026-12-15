// Shared wireframe glue for the Factory Loop "Work" screens: renders the one rail
// every page shares and switches page states. Not product code.
//
// Page contract:
//   <body data-active="runs|workflows|waiting|improvements|system:<Label>">
//   <select id="state"> in the .proto-bar lists the page's states; the choice is
//   mirrored to body[data-state] and location.hash (#state=<value>) so a state can
//   be linked and captured. Elements carrying data-show="a b" render only in those states.
//   <aside class="rail" data-rail> receives the rail.
(function () {
  const SYSTEM = ['Health', 'Settings', 'Memory', 'Knowledge', 'Scheduling', 'Projects'];

  // opts: active, waiting (count), tasks, workflows (visibility flags), systemOpen, annotate
  function railHtml(opts) {
    const o = Object.assign({ active: '', waiting: 3, tasks: true, workflows: true, systemOpen: false, annotate: false }, opts);
    const tag = (cls, text) => (o.annotate ? ` <span class="tag-${cls}">${text}</span>` : '');
    const item = (key, label, href, extra) =>
      `<a class="nav-item${o.active === key ? ' active' : ''}" href="${href}"${o.active === key ? ' aria-current="page"' : ''}>` +
      `<span class="ico" aria-hidden="true"></span>${label}${extra || ''}</a>`;
    const work = [];
    if (o.tasks || o.workflows) work.push(item('runs', 'Runs', 'runs-list.html'));
    if (o.workflows) work.push(item('workflows', 'Workflows', 'workflow-list.html'));
    if (o.tasks || o.workflows) {
      work.push(item('waiting', 'Waiting on you', 'runs-list.html#state=waiting',
        o.waiting > 0 ? `<span class="count" aria-label="${o.waiting} waiting">${o.waiting}</span>` : ''));
    }
    if (o.workflows) work.push(item('improvements', 'Improvements', 'improvement-inbox.html'));
    const systemActive = o.active.startsWith('system:') ? o.active.slice(7) : '';
    return `
      <div class="rail-head"><span class="logo" aria-hidden="true"></span>DartClaw<span class="spacer"></span>
        <button class="icon-btn" type="button" aria-label="Collapse the rail">&#8676;</button></div>
      <div class="rail-row"><button class="rail-search" type="button">Search <kbd>&#8984;K</kbd></button>
        <button class="icon-btn" type="button" aria-label="New chat">+</button></div>
      ${work.length ? `<nav class="work" aria-label="Work">
        <div class="rail-label">Work${tag('new', 'new')}</div>${work.join('')}</nav>` : ''}
      <div class="rail-row"><button class="rail-scope" type="button">All projects <span aria-hidden="true">&#9662;</span></button>
        <button class="icon-btn" type="button" aria-label="View options">&#8801;</button></div>
      <button class="rail-attention" type="button"><span class="status waiting">2 chats waiting on you</span>${tag('moved', 'reworded')}</button>
      <div class="rail-scroll">
        <div class="rail-label">Pinned</div><div class="rail-item"><span class="ico"></span>Agent</div>
        <div class="rail-label">Channels</div>
        <div class="rail-item"><span class="ph"></span></div><div class="rail-item"><span class="ph"></span></div>
        <div class="rail-label">Chats</div>
        <div class="rail-item"><span class="ph"></span></div><div class="rail-item"><span class="ph"></span></div>
        <div class="rail-item"><span class="ph"></span></div><div class="rail-item"><span class="ph"></span></div>
      </div>
      <details class="system"${o.systemOpen || systemActive ? ' open' : ''}>
        <summary>System${systemActive ? ' &middot; ' + systemActive : ''}</summary>
        <nav aria-label="System navigation">
          ${SYSTEM.map((s) => `<a class="nav-item${s === systemActive ? ' active' : ''}" href="#"><span class="ico"></span>${s}</a>`).join('')}
        </nav>
      </details>`;
  }
  window.factoryRailHtml = railHtml;

  function applyState(state) {
    document.body.dataset.state = state;
    document.querySelectorAll('[data-show]').forEach((el) => {
      el.hidden = !el.dataset.show.split(' ').includes(state);
    });
    document.dispatchEvent(new CustomEvent('wireframe:state', { detail: state }));
  }

  document.addEventListener('DOMContentLoaded', () => {
    const rail = document.querySelector('[data-rail]');
    if (rail && !rail.dataset.rail) rail.innerHTML = railHtml({ active: document.body.dataset.active || '' });

    const select = document.getElementById('state');
    const fromHash = () => (location.hash.match(/state=([\w-]+)/) || [])[1];
    const initial = fromHash() || (select ? select.value : 'default');
    if (select) {
      if ([...select.options].some((opt) => opt.value === initial)) select.value = initial;
      select.addEventListener('change', () => { history.replaceState(null, '', '#state=' + select.value); applyState(select.value); });
    }
    applyState(select ? select.value : initial);
    window.addEventListener('hashchange', () => {
      const s = fromHash();
      if (s && select) { select.value = s; applyState(select.value); }
    });

    const toggle = document.querySelector('.menu-toggle');
    if (toggle) {
      toggle.addEventListener('click', () => {
        const open = document.body.classList.toggle('drawer-open');
        toggle.setAttribute('aria-expanded', String(open));
      });
      document.addEventListener('keydown', (e) => { if (e.key === 'Escape') document.body.classList.remove('drawer-open'); });
      document.querySelector('.main').addEventListener('click', (e) => {
        if (!e.target.closest('.menu-toggle')) document.body.classList.remove('drawer-open');
      });
    }
  });
})();
