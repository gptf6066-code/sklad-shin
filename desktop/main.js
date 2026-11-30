/* Чарх — версия для компьютера (Windows). Та же программа, что и на телефоне. */
const { app, BrowserWindow, shell, Menu, session } = require('electron');
const path = require('path');

if (!app.requestSingleInstanceLock()) { app.quit(); }
let win = null;

function createWindow() {
  win = new BrowserWindow({
    width: 1280, height: 860, minWidth: 380, minHeight: 560,
    title: 'Чарх', backgroundColor: '#F4F5F9', show: false,
    icon: path.join(__dirname, 'app', 'icon.png'),
    autoHideMenuBar: true,
    webPreferences: { contextIsolation: true, nodeIntegration: false, spellcheck: false }
  });
  Menu.setApplicationMenu(null);
  win.loadFile(path.join(__dirname, 'app', 'index.html'));
  win.once('ready-to-show', () => { win.maximize(); win.show(); });
  // links to websites open in the normal browser
  win.webContents.setWindowOpenHandler(({ url }) => { if (/^https?:/.test(url)) shell.openExternal(url); return { action: 'deny' }; });
  win.webContents.on('will-navigate', (e, url) => { if (!url.startsWith('file:')) { e.preventDefault(); shell.openExternal(url); } });
  // F5 reload, Ctrl+P print, Ctrl +/- zoom, F11 full screen
  win.webContents.on('before-input-event', (e, i) => {
    if (i.type !== 'keyDown') return;
    if (i.key === 'F5') win.webContents.reload();
    if (i.key === 'F11') win.setFullScreen(!win.isFullScreen());
    if (i.control && (i.key === '=' || i.key === '+')) win.webContents.setZoomLevel(win.webContents.getZoomLevel() + 0.5);
    if (i.control && i.key === '-') win.webContents.setZoomLevel(win.webContents.getZoomLevel() - 0.5);
    if (i.control && i.key === '0') win.webContents.setZoomLevel(0);
  });
}

app.whenReady().then(() => {
  // Excel reports: saved to «Загрузки» and opened at once (in Excel / LibreOffice)
  session.defaultSession.on('will-download', (event, item) => {
    const file = path.join(app.getPath('downloads'), item.getFilename());
    item.setSavePath(file);
    item.once('done', (e, state) => { if (state === 'completed') shell.openPath(file); });
  });
  createWindow();
  app.on('activate', () => { if (BrowserWindow.getAllWindows().length === 0) createWindow(); });
});
app.on('second-instance', () => { if (win) { if (win.isMinimized()) win.restore(); win.focus(); } });
app.on('window-all-closed', () => { app.quit(); });
