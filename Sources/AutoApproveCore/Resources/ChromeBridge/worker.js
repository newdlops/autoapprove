import {perform, site} from './tabs.js';

let port;
let serial = Promise.resolve();
function connect() {
  if (port) return;
  const channel = chrome.runtime.connectNative('com.autoapprove.codex');
  port = channel;
  channel.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    port = undefined;
    chrome.alarms.create('reconnect', {delayInMinutes:1});
  });
  channel.onMessage.addListener(({id,command}) => {
    const deadline = Date.now() + 15000;
    serial = serial.then(async () => {
      if (channel !== port) return;
      try {
        if (Date.now() > deadline) throw Error('요청 대기 시간이 지났습니다.');
        const result = await perform(chrome, command);
        if (channel === port) channel.postMessage({id,result});
      } catch (error) {
        if (channel === port) channel.postMessage({id,error:error.message});
      }
    }).catch(() => {});
  });
}
chrome.alarms.onAlarm.addListener(connect);
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.action.onClicked.addListener(async tab => {
  let text = '!';
  try {
    if (tab.incognito) throw Error();
    const origins = [site(tab.url)];
    const enabled = (await chrome.permissions.getAll()).origins.includes(origins[0]);
    if (enabled) {
      if (await chrome.permissions.remove({origins})) text = 'OFF';
    } else if (await chrome.permissions.request({origins})) text = 'ON';
    connect();
  } finally {
    await chrome.action.setBadgeText({tabId:tab.id,text});
  }
});
connect();
