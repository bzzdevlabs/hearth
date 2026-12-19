// IndexedDB store for paired devices. The device key is a non-extractable CryptoKey (structured clone).

const DB = 'hearth-remote';
const STORE = 'devices';

function open() {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB, 1);
    req.onupgradeneeded = () => { req.result.createObjectStore(STORE, { keyPath: 'host' }); };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error || new Error('IndexedDB unavailable'));
  });
}

async function tx(mode, fn) {
  const db = await open();
  try {
    return await new Promise((resolve, reject) => {
      const t = db.transaction(STORE, mode);
      const r = fn(t.objectStore(STORE));
      t.oncomplete = () => resolve(r && r.result);
      t.onerror = () => reject(t.error);
      t.onabort = () => reject(t.error);
    });
  } finally { db.close(); }
}

export const getDevice = (host) => tx('readonly', (s) => s.get(host));
export const putDevice = (rec) => tx('readwrite', (s) => s.put(rec));
export const deleteDevice = (host) => tx('readwrite', (s) => s.delete(host));
export const clearDevices = () => tx('readwrite', (s) => s.clear());
