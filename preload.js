const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('electronAPI', {
  minimize: () => ipcRenderer.send('window-minimize'),
  maximize: () => ipcRenderer.send('window-maximize'),
  close:    () => ipcRenderer.send('window-close'),
  onHotkey: (cb) => ipcRenderer.on('hotkey', (_, action) => cb(action)),
  runScript: (action, map, difficulty, resolution) => ipcRenderer.send('run-script', action, map, difficulty, resolution),
  onStatus: (cb) => ipcRenderer.on('status-update', (_, status) => cb(status)),
  onStats: (cb) => ipcRenderer.on('stats-update', (_, stats) => cb(stats)),
  getSettings: () => ipcRenderer.invoke('get-settings'),
  saveSettings: (settings) => ipcRenderer.send('save-settings', settings),
  testWebhook: (url, pingId) => ipcRenderer.invoke('test-webhook', url, pingId),
  testReport: (url) => ipcRenderer.invoke('test-report', url),
  getLifetimeStats: () => ipcRenderer.invoke('get-lifetime-stats'),
  getOcrDefaults: () => ipcRenderer.invoke('get-ocr-defaults'),
  testOcrRegion: (region) => ipcRenderer.invoke('test-ocr-region', region),
  onUpdateEvent: (cb) => ipcRenderer.on('update-event', (_, data) => cb(data)),
  downloadUpdate: () => ipcRenderer.invoke('download-update'),
  installUpdate: () => ipcRenderer.invoke('install-update'),
  getAppVersion: () => ipcRenderer.invoke('get-app-version'),
  getWhatsNew: () => ipcRenderer.invoke('get-whats-new'),
  openLink: (key) => ipcRenderer.send('open-link', key),
});