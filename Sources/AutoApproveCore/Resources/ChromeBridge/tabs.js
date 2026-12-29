export function site(raw) {
  const url = new URL(raw);
  if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password)
    throw Error('일반 웹 주소만 열 수 있습니다.');
  return url.protocol + '//' + url.hostname + '/*';
}

// Executed in an isolated world. Never evaluate text supplied by the caller.
export function page({action, selector, value, offset = 0}, expectedURL) {
  if (document.visibilityState !== 'hidden' || location.href !== expectedURL)
    throw Error('페이지가 선택되거나 변경됐습니다.');
  if (action === 'read') {
    const text = document.body?.innerText || '';
    const links = [...document.links].filter(a => a.getClientRects().length && /^https?:/.test(a.href))
      .slice(0, 100).map(a => ({text: a.innerText.slice(0, 100), url: a.href.slice(0, 512)}));
    const controls = [...document.querySelectorAll('button, input, textarea, [role=button]')]
      .filter(el => el.getClientRects().length && !el.matches('[type=password],[type=file]'))
      .slice(0, 100).map(el => ({
        label: (el.getAttribute('aria-label') || el.innerText || el.placeholder || el.name || '').slice(0, 120),
        selector: el.id ? '#' + CSS.escape(el.id) : path(el)
      }));
    function path(el) {
      const parts = [];
      while (el && el !== document.documentElement) {
        parts.unshift(':nth-child(' + (1 + [...el.parentElement.children].indexOf(el)) + ')');
        el = el.parentElement;
      }
      return 'html > ' + parts.join(' > ');
    }
    return {title: document.title, text: text.slice(offset, offset + 24000),
      nextOffset: text.length > offset + 24000 ? offset + 24000 : null, links, controls};
  }
  const matches = document.querySelectorAll(selector);
  const el = matches[0];
  if (matches.length !== 1 || !el.getClientRects().length || el.matches(':disabled,[aria-disabled=true]'))
    throw Error('표시된 요소 하나를 지정하세요.');
  if (action === 'fill') {
    if (typeof value !== 'string' || !(el instanceof HTMLTextAreaElement ||
        (el instanceof HTMLInputElement && ['text','search','url','email','tel','number'].includes(el.type))) ||
        el.readOnly || /password|one-time-code|cc-/.test(el.autocomplete))
      throw Error('일반 텍스트 입력란만 지원합니다.');
    const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
    for (const name of ['input','change']) el.dispatchEvent(new Event(name, {bubbles:true}));
  } else if (action === 'click') {
    if (!el.matches('button,[role=button],input[type=button],input[type=checkbox],input[type=radio]') ||
        el.closest('a, [formtarget], form[target]') || el.matches('[aria-haspopup=dialog]'))
      throw Error('일반 버튼만 지원합니다. 링크는 open으로 여세요.');
    el.click();
  } else throw Error('지원하지 않는 작업입니다.');
  return {dispatched:true};
}

export async function perform(api, command) {
  const {action, session, tabID, url, title} = command;
  if (action === 'status') return {connected:true};
  if (!session) throw Error('세션이 없습니다.');
  const key = 'workspace:' + session;
  const storage = api.storage.session;
  const state = (await storage.get(key))[key] || {ids:[]};
  const tabs = (await api.tabs.query({})).filter(t => state.ids.includes(t.id) && t.groupId === state.group);
  const save = ids => storage.set({[key]:{group:state.group, ids}});
  const info = t => ({tabID:t.id, active:t.active, status:t.status, title:t.title, url:t.url});
  if (action === 'list') return {tabs:tabs.map(info)};
  async function allowed(raw) {
    if (!await api.permissions.contains({origins:[site(raw)]}))
      throw Error('이 사이트에서 AutoApprove 확장 아이콘을 눌러 접근을 허용하세요.');
  }
  if (action === 'open') {
    await allowed(url);
    const options = tabs.length ? {windowId:tabs[0].windowId} : {};
    const tab = await api.tabs.create({...options, active:false, url:'about:blank'});
    try {
      if (tab.active || tab.incognito) throw Error('일반 창의 비활성 탭이 필요합니다.');
      state.group = await api.tabs.group({tabIds:[tab.id], ...(tabs.length ? {groupId:state.group} : {})});
      if (!tabs.length) {
        const label = String(title || session.slice(0, 8)).replace(/[\x00-\x1f]/g,' ').slice(0,40);
        await api.tabGroups.update(state.group, {title:'Codex · ' + label, color:'blue'});
      }
      await save([...tabs.map(t => t.id), tab.id]);
      const current = await api.tabs.get(tab.id);
      if (current.active || current.groupId !== state.group) throw Error('탭 상태가 바뀌었습니다.');
      return info(await api.tabs.update(tab.id,{url, active:false}));
    } catch (error) {
      const current = await api.tabs.get(tab.id).catch(() => null);
      if (current && !current.active && current.url === 'about:blank' && !current.pendingUrl &&
          (current.groupId === state.group || current.groupId === -1)) await api.tabs.remove(tab.id);
      throw error;
    }
  }
  const tab = tabs.find(t => t.id === tabID);
  if (!tab || tab.active || tab.incognito) throw Error('이 세션 그룹의 비활성 탭만 조작할 수 있습니다.');
  if (action === 'close') {
    if (tab.pinned || tab.audible) throw Error('고정 또는 재생 중인 탭입니다.');
    await api.tabs.remove(tabID);
    await save(tabs.map(t => t.id).filter(id => id !== tabID));
    return {closed:true};
  }
  if (!['read','click','fill'].includes(action)) throw Error('지원하지 않는 작업입니다.');
  if (!tab.url || tab.status !== 'complete') throw Error('로딩 중이거나 접근 권한이 없습니다.');
  await allowed(tab.url);
  const [frame] = await api.scripting.executeScript({target:{tabId:tabID},func:page,args:[command,tab.url]});
  if (!frame?.result) throw Error('페이지가 바뀌었거나 요소를 조작할 수 없습니다. 다시 읽어 주세요.');
  return frame.result;
}
