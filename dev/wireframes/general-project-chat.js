const page = document.body.dataset.page;
const query = new URLSearchParams(location.search);
const fixture = document.getElementById('fixture');
const scenario = document.getElementById('scenario');
const feedback = document.getElementById('prototype-feedback');
const dialog = document.getElementById('move-dialog');
const error = document.getElementById('move-error');
const draft = document.getElementById('draft');
const mobileMenu = document.querySelector('.mobile-menu');
let changingScenario = false;
const seededProject = page === 'project';
const newProjectChat = seededProject && query.get('new') === '1';
const newGeneralChat = page === 'general' && query.get('new') === '1';
const initialProject = seededProject && query.get('project') === 'Cookbook' ? 'Cookbook' : 'Website';
const state = {
  configured: seededProject || query.get('projects') === '1',
  agent: page === 'general' && !newGeneralChat && location.hash !== '#weekend-plans' && query.get('chat') !== 'weekend',
  project: seededProject ? initialProject : null,
  title: seededProject ? (newProjectChat ? `New ${initialProject} chat` : 'Refresh homepage') : (newGeneralChat ? 'New chat' : 'Agent'),
  messages: seededProject && !newProjectChat && initialProject === 'Website' ? [
    ['You', 'Can you review the homepage and suggest a clearer headline?'],
    ['Assistant', 'I’ll review the current page, then suggest a headline that makes the product’s purpose clear.'],
    ['You', 'Keep it concise and friendly.'],
  ] : [],
  markers: [],
  destination: null,
  focusBeforeDialog: null,
};
if (page === 'general' && !state.agent && !newGeneralChat) {
  state.title = 'Weekend plans';
  state.messages = [
    ['You', 'Can you suggest a relaxed Saturday plan?'],
    ['Assistant', 'A walk, lunch at a café, and a quiet evening could make for a relaxed Saturday.'],
  ];
}
fixture.value = state.configured ? 'configured' : 'none';

function generalUrl(chat) {
  const params = new URLSearchParams();
  if (state.configured) params.set('projects', '1');
  if (chat === 'new') params.set('new', '1');
  else params.set('chat', chat);
  return `general-chat.html?${params}`;
}

function navMarkup() {
  const generalCurrent = !state.project && !state.agent;
  const websiteCurrent = state.project === 'Website';
  const cookbookCurrent = state.project === 'Cookbook';
  const currentLink = '<a class="indent selected" href="#transcript" aria-current="page">' + state.title + '</a>';
  const weekendSeed = state.project && state.title === 'Weekend plans' ? '' : `<a class="indent" href="${generalUrl('weekend')}">Weekend plans</a>`;
  const chats = generalCurrent && state.title === 'Weekend plans'
    ? currentLink
    : generalCurrent ? `${weekendSeed}${currentLink}` : weekendSeed || '<span class="nav-disabled indent">No other chats</span>';
  const refreshSeed = state.title === 'Refresh homepage' && !websiteCurrent ? '' : '<a class="indent" href="project-chat.html">Refresh homepage</a>';
  const projectChat = websiteCurrent && state.title === 'Refresh homepage' ? currentLink : `${refreshSeed}${websiteCurrent ? currentLink : ''}`;
  const projects = state.configured ? `
    <div class="nav-label">Projects</div>
    <details open><summary>Website</summary>${projectChat}<a class="indent nav-button" href="project-chat.html?new=1">＋ New chat in Website</a></details>
    <details ${cookbookCurrent ? 'open' : ''}><summary>Cookbook</summary>${cookbookCurrent ? currentLink : '<span class="nav-disabled indent">No chats yet</span>'}<a class="indent nav-button" href="project-chat.html?new=1&amp;project=Cookbook">＋ New chat in Cookbook</a></details>` : '';
  return `<div class="nav-shell">
    <div class="brand">❯ DartClaw</div>
    <div class="nav-actions"><button class="secondary illustrative" type="button" data-feedback="Search is illustrative in this wireframe.">Search</button><a class="nav-button" href="${generalUrl('new')}">＋ New chat</a></div>
    <nav class="nav" aria-label="Chats and projects">
      <div class="nav-label">Pinned</div><a class="${state.agent ? 'selected' : ''}" href="${generalUrl('agent')}" ${state.agent ? 'aria-current="page"' : ''}>Agent</a>
      <div class="nav-label">Chats</div>${chats}${projects}
    </nav>
    <details class="system"><summary>System</summary><a href="project-management.html">Add project</a></details>
  </div>`;
}

function renderNav() {
  const markup = navMarkup();
  document.getElementById('desktop-nav').innerHTML = markup;
  document.getElementById('mobile-nav').innerHTML = markup;
}

function addMessage(container, speaker, text) {
  const article = document.createElement('article');
  article.className = `message ${speaker === 'You' ? 'user' : 'assistant'}`;
  const name = document.createElement('strong');
  name.textContent = speaker;
  const paragraph = document.createElement('p');
  paragraph.textContent = text;
  article.append(name, paragraph);
  container.append(article);
}

function renderTranscript() {
  const transcript = document.getElementById('transcript');
  transcript.replaceChildren();
  if (scenario.value === 'unavailable' && state.project) {
    const notice = document.createElement('div');
    notice.className = 'notice';
    notice.setAttribute('role', 'status');
    notice.innerHTML = `<p>${state.project} is unavailable. Your chat and draft are preserved. Sending is paused.</p><button class="secondary" type="button" data-action="recover">Move to general chat</button>`;
    transcript.append(notice);
  }
  if (!state.messages.length) {
    const welcome = document.createElement('div');
    welcome.className = 'welcome';
    welcome.innerHTML = state.agent
      ? '<h2>Ready when you are</h2><p>Ask a question, research a topic, or plan something together.</p>'
      : state.project
        ? `<h2>Start a conversation</h2><p>This chat will use ${state.project} as its project context.</p>`
        : '<h2>Start a conversation</h2><p>Ask anything to begin.</p>';
    transcript.append(welcome);
  }
  for (const [speaker, text] of state.messages) addMessage(transcript, speaker, text);
  for (const text of state.markers) {
    const marker = document.createElement('div');
    marker.className = 'marker';
    marker.textContent = text;
    transcript.append(marker);
  }
}

function render() {
  renderNav();
  document.getElementById('chat-title').textContent = state.title;
  const badge = document.getElementById('project-badge');
  badge.hidden = !state.project;
  badge.textContent = state.project || '';
  document.getElementById('move-trigger').hidden = state.agent || !state.configured;
  scenario.querySelector('option[value="unavailable"]').disabled = !state.project;
  const context = document.getElementById('context-details');
  context.hidden = !state.project;
  if (state.project) {
    document.getElementById('context-summary').textContent = `Context: ${state.project}`;
    const detail = state.project === 'Website'
      ? ['website', 'Keep page copy clear and concise.']
      : ['cookbook', 'Prefer tested recipes and short steps.'];
    document.getElementById('context-popover').innerHTML = `<strong>${state.project} project</strong><p>Example working directory: <code>/projects/${detail[0]}</code></p><p>Project instruction: ${detail[1]}</p>`;
  } else {
    context.open = false;
  }
  draft.placeholder = state.project ? `Message in ${state.project}…` : 'Ask anything…';
  const send = document.getElementById('send');
  send.disabled = scenario.value === 'unavailable' && Boolean(state.project);
  send.title = send.disabled ? `Sending is paused while ${state.project} is unavailable.` : 'Illustrative send control';
  renderTranscript();
}

function pickDestination(destination) {
  state.destination = destination;
  for (const button of document.querySelectorAll('#destinations button')) {
    button.setAttribute('aria-pressed', button.dataset.destination === destination ? 'true' : 'false');
  }
  const unavailable = state.project === 'Website' ? 'Cookbook' : 'Website';
  document.getElementById('confirm-move').disabled = !destination || destination === (state.project || 'General chat')
    || (scenario.value === 'destination-unavailable' && destination === unavailable);
  if (scenario.value === 'destination-unavailable') {
    error.hidden = destination !== unavailable;
    error.textContent = error.hidden ? '' : `${unavailable} is unavailable. This chat and draft remain in ${state.project || 'general chat'}. Choose another destination.`;
  }
}

function openMove(preferred) {
  if (state.agent || !state.configured) return;
  state.focusBeforeDialog = document.activeElement;
  const current = state.project || 'General chat';
  const destinations = document.getElementById('destinations');
  destinations.replaceChildren();
  for (const destination of ['General chat', 'Website', 'Cookbook']) {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'secondary';
    button.dataset.destination = destination;
    button.textContent = destination === current ? `${destination} · current` : destination;
    button.disabled = destination === current;
    button.addEventListener('click', () => pickDestination(destination));
    destinations.append(button);
  }
  error.hidden = true;
  error.textContent = '';
  const unavailable = state.project === 'Website' ? 'Cookbook' : 'Website';
  pickDestination(preferred || (scenario.value === 'destination-unavailable' ? unavailable : state.project ? 'General chat' : 'Website'));
  const presetErrors = {
    pending: 'This chat has work in progress. Finish or cancel it before moving.',
    invalid: 'homepage-brief.md cannot be used in the destination. Remove or replace this reference before moving.',
    stale: 'This chat changed elsewhere. Review its current context, then try again.',
  };
  if (presetErrors[scenario.value]) {
    error.textContent = presetErrors[scenario.value];
    error.hidden = false;
  }
  if (!dialog.open) dialog.showModal();
  destinations.querySelector('button:not(:disabled)')?.focus();
  if (scenario.value === 'chat') scenario.value = 'move';
}

fixture.addEventListener('change', () => {
  if (fixture.value === 'none' && state.project) {
    location.href = 'general-chat.html';
    return;
  }
  state.configured = fixture.value === 'configured';
  render();
});

scenario.addEventListener('change', () => {
  if (dialog.open) {
    changingScenario = true;
    dialog.close();
  }
  if (scenario.value !== 'chat' && state.agent) {
    state.agent = false;
    state.title = 'Weekend plans';
    state.messages = [
      ['You', 'Can you suggest a relaxed Saturday plan?'],
      ['Assistant', 'A walk, lunch at a café, and a quiet evening could make for a relaxed Saturday.'],
    ];
  }
  if (scenario.value !== 'chat' && !state.configured) {
    state.configured = true;
    fixture.value = 'configured';
  }
  if (scenario.value === 'unavailable' && !state.project) scenario.value = 'chat';
  render();
  if (['move', 'pending', 'destination-unavailable', 'invalid', 'stale'].includes(scenario.value)) openMove();
});

document.addEventListener('click', event => {
  const button = event.target.closest('button');
  if (!button) return;
  if (button.id === 'move-trigger') openMove();
  if (button.dataset.action === 'recover') openMove('General chat');
  if (button.dataset.feedback) feedback.textContent = button.dataset.feedback;
});

document.getElementById('cancel-move').addEventListener('click', () => dialog.close());
document.getElementById('confirm-move').addEventListener('click', () => {
  if (['pending', 'invalid', 'stale'].includes(scenario.value)) return;
  if (scenario.value === 'destination-unavailable' && state.destination === (state.project === 'Website' ? 'Cookbook' : 'Website')) return;
  const previous = state.project || 'general chat';
  state.project = state.destination === 'General chat' ? null : state.destination;
  state.markers.push(`Moved from ${previous} to ${state.project || 'general chat'}. New messages use this context.`);
  feedback.textContent = `Chat moved to ${state.project || 'general chat'}.`;
  scenario.value = 'chat';
  dialog.close();
  render();
});
dialog.addEventListener('close', () => {
  if (changingScenario) {
    changingScenario = false;
    return;
  }
  if (scenario.value !== 'unavailable') scenario.value = 'chat';
  if (state.focusBeforeDialog?.isConnected) state.focusBeforeDialog.focus();
  else draft.focus();
});

document.getElementById('composer').addEventListener('submit', event => {
  event.preventDefault();
  feedback.textContent = 'Sending is illustrative in this wireframe. Your draft stays here.';
});

function positionMobileNav() {
  if (mobileMenu.open) {
    mobileMenu.style.setProperty('--mobile-nav-top', `${mobileMenu.getBoundingClientRect().bottom}px`);
  }
}
mobileMenu.addEventListener('toggle', positionMobileNav);
window.addEventListener('resize', positionMobileNav);

render();
