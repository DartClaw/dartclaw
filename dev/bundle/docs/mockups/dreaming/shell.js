(() => {
  const page = location.pathname.split('/').pop();
  const chat = page === 'conversation.html';
  const main = document.querySelector('#main-content');
  const menu = [
    ['Memory', 'memory', 'memory.html#overview'],
    ['Scheduling', 'scheduling', 'scheduling.html'],
    ['Settings', 'settings', 'scheduling.html#settings']
  ];
  main.insertAdjacentHTML('beforebegin', `
    <a class="skip-link" href="#main-content">Skip to content</a>
    <div class="shell">
      <aside class="sidebar" id="app-sidebar" aria-label="DartClaw">
        <div class="sidebar-header">
          <span class="claw-mark" aria-hidden="true"></span><span class="logo">DartClaw</span>
          <button type="button" class="btn btn-ghost btn-icon sidebar-close" aria-label="Close sidebar" data-icon="x"></button>
        </div>
        <div class="sidebar-body">
          <div class="sidebar-section">
            <div class="sidebar-section-label">Work</div>
            <span class="sidebar-nav-item" data-icon="tasks">Runs</span>
            <span class="sidebar-nav-item" data-icon="workflows">Workflows</span>
            <span class="sidebar-nav-item" data-icon="clock">Waiting on you</span>
            <span class="sidebar-nav-item" data-icon="wrench">Improvements</span>
          </div>
          <nav class="session-list sidebar-section" aria-label="Chats">
            <div class="sidebar-section-label">Chats</div>
            <a class="session-item" href="conversation.html" data-icon="message-circle">Launch planning</a>
          </nav>
          <div class="sidebar-footer">
            <details class="sidebar-system-menu">
              <summary class="sidebar-system-trigger">
                <span class="sidebar-system-trigger-label" data-icon="server">System</span>
                <span class="sidebar-system-chevron" data-icon="chevron-up" aria-hidden="true"></span>
              </summary>
              <nav class="sidebar-system-panel" aria-label="System navigation">
              ${menu.map(([label, icon, url]) => `<a class="sidebar-nav-item" href="${url}" data-icon="${icon}">${label}</a>`).join('')}
              </nav>
            </details>
          </div>
        </div>
      </aside>
      <button type="button" class="sidebar-scrim" tabindex="-1" aria-label="Close sidebar"></button>
      <header class="topbar">
        <button type="button" class="btn btn-ghost btn-icon menu-toggle" aria-label="Open sidebar" aria-controls="app-sidebar" aria-expanded="false" data-icon="menu"></button>
        <h1 class="session-title-static t-page-title"></h1>
        <div class="topbar-actions">
          <a class="btn btn-ghost btn-sm" href="index.html">Mockup</a>
          <button type="button" class="btn btn-ghost btn-icon" data-theme-button aria-label="Use light theme"><span class="icon icon-sun" aria-hidden="true"></span></button>
        </div>
      </header>
    </div>`);
  const select = selector => document.querySelector(selector);
  select('.shell').append(main);
  const title = select('.topbar h1');
  const drawer = select('.sidebar');
  const open = select('.menu-toggle');
  const close = select('.sidebar-close');
  const system = select('.sidebar-system-menu');
  const theme = select('[data-theme-button]');
  theme.onclick = () => {
    const light = document.documentElement.dataset.theme !== 'light';
    document.documentElement.dataset.theme = light ? 'light' : 'dark';
    theme.firstElementChild.className = light ? 'icon icon-moon' : 'icon icon-sun';
    theme.setAttribute('aria-label', light ? 'Use dark theme' : 'Use light theme');
  };
  function showDrawer(show) {
    if (show === drawer.classList.contains('open')) return;
    drawer.classList.toggle('open', show);
    open.setAttribute('aria-expanded', String(show));
    for (const element of [select('.skip-link'), select('.topbar'), main]) element.inert = show;
    if (show) {
      // The close button inherits hidden visibility during the opening transition.
      Promise.allSettled(drawer.getAnimations().map(anim => anim.finished)).then(() => {
        if (drawer.classList.contains('open')) close.focus({preventScroll: true});
      });
    } else {
      system.open = false;
      open.focus();
    }
  }
  open.onclick = () => showDrawer(true);
  close.onclick = select('.sidebar-scrim').onclick = () => showDrawer(false);
  select('.skip-link').onclick = event => {
    event.preventDefault();
    main.focus();
  };
  drawer.onclick = event => {
    if (!event.target.closest('a')) return;
    system.open = false;
    showDrawer(false);
  };
  document.addEventListener('keydown', event => {
    if (event.key === 'Tab' && drawer.classList.contains('open')) {
      const last = system.open ? system.querySelector('a:last-child') : system.querySelector('summary');
      if (document.activeElement === (event.shiftKey ? close : last)) {
        event.preventDefault();
        (event.shiftKey ? last : close).focus();
      }
    }
    if (event.key !== 'Escape') return;
    if (drawer.classList.contains('open')) showDrawer(false);
    else if (system.open) {
      system.open = false;
      system.querySelector('summary').focus();
    }
  });
  document.addEventListener('pointerdown', event => {
    if (!system.contains(event.target)) system.open = false;
  });
  matchMedia('(max-width: 768px)').addEventListener('change', () => showDrawer(false));

  function heading(label) {
    title.textContent = label;
    document.title = label + ' · DartClaw';
    for (const item of drawer.querySelectorAll('a')) {
      const current = item.textContent === label;
      item.classList.toggle('active', current);
      if (current) item.setAttribute('aria-current', 'page');
      else item.removeAttribute('aria-current');
    }
    select('.sidebar-system-trigger-label').textContent = menu.some(([name]) => name === label) ? 'System · ' + label : 'System';
  }
  window.chatTitle = heading;
  function refresh() {
    if (chat) heading('Launch planning');
    else if (page === 'memory.html') heading('Memory');
    else heading(location.hash.startsWith('#settings') ? 'Settings' : 'Scheduling');
  }
  refresh();
  window.addEventListener('hashchange', refresh);
})();
