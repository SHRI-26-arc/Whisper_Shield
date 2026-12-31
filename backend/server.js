
const express = require('express');
const http = require('http');
const path = require('path');
const fs = require('fs');
const crypto = require('crypto');
const { Server } = require('socket.io');
const multer = require('multer');

const app = express();
const server = http.createServer(app);

const io = new Server(server, {
  cors: { origin: '*' },
});

const PORT = Number(process.env.PORT) || 3000;
const UPLOAD_DIR = process.env.UPLOAD_DIR
  ? path.resolve(process.env.UPLOAD_DIR)
  : path.join(__dirname, 'uploads');

fs.mkdirSync(UPLOAD_DIR, { recursive: true });

app.use(express.json({ limit: '100kb' }));

// Serve uploaded recordings so they can be played/downloaded directly in a
// browser, e.g. https://<host>/uploads/<filename>.
// NOTE: on Render's free tier this is EPHEMERAL disk — files are wiped on
// restart/redeploy. Firebase Storage (next step) is required for durability.
app.use('/uploads', express.static(UPLOAD_DIR));

// ------------------------------------------------------------
// IN-MEMORY INCIDENT STORE (NO DATABASE IN THIS STEP)
// ------------------------------------------------------------

const incidents = new Map();

function normalizeLocation(location, fallbackTimestamp) {
  if (
    !location ||
    typeof location !== 'object' ||
    typeof location.lat !== 'number' ||
    typeof location.lng !== 'number'
  ) {
    return null;
  }

  return {
    lat: location.lat,
    lng: location.lng,
    accuracy: typeof location.accuracy === 'number' ? location.accuracy : null,
    timestamp: fallbackTimestamp,
  };
}

function recordLocationUpdate({ incidentId, alertId, location, timestamp }) {
  const id =
    typeof incidentId === 'string' && incidentId.trim().length > 0
      ? incidentId.trim()
      : null;

  const ts =
    typeof timestamp === 'string' && timestamp.trim().length > 0
      ? timestamp
      : new Date().toISOString();

  const point = normalizeLocation(location, ts);
  if (!id || !point) {
    return null;
  }

  const existing = incidents.get(id);
  if (existing) {
    if (existing.alertId == null && alertId != null) {
      existing.alertId = alertId;
    }
    existing.lastLocation = point;
    existing.lastUpdatedAt = ts;
    existing.locationHistory.push(point);
    return existing;
  }

  const minimalIncident = {
    incidentId: id,
    alertId: alertId ?? null,
    triggerType: null,
    location: point,
    timestamp: ts,
    status: 'active',
    locationHistory: [point],
    lastLocation: point,
    lastUpdatedAt: ts,
    acknowledged: false,
    acknowledgedAt: null,
    acknowledgedBy: null,
  };

  incidents.set(id, minimalIncident);
  return minimalIncident;
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

// ------------------------------------------------------------
// AUDIO VALIDATION
// ------------------------------------------------------------

const allowedAudioTypes = new Set([
  'audio/mp4',
  'audio/m4a',
  'audio/x-m4a',
  'audio/mpeg',
  'audio/aac',
  'audio/wav',
  'audio/x-wav',
  'audio/ogg',
  'audio/webm',
  'audio/3gpp',
  'application/octet-stream',
]);

const allowedExtensions = new Set([
  '.m4a',
  '.mp4',
  '.mp3',
  '.aac',
  '.wav',
  '.ogg',
  '.webm',
  '.3gp',
]);

const storage = multer.diskStorage({
  destination: (req, file, cb) => {
    cb(null, UPLOAD_DIR);
  },

  filename: (req, file, cb) => {
    const ext = path.extname(file.originalname).toLowerCase();
    const uniqueName = `${crypto.randomUUID()}${ext}`;

    cb(null, uniqueName);
  },
});

const upload = multer({
  storage,
  limits: {
    fileSize: 10 * 1024 * 1024,
    files: 1,
    fields: 10,
  },

  fileFilter: (req, file, cb) => {
    const ext = path.extname(file.originalname).toLowerCase();
    const mime = file.mimetype.toLowerCase();

    if (
      allowedExtensions.has(ext) &&
      allowedAudioTypes.has(mime)
    ) {
      return cb(null, true);
    }

    cb(new Error(
      `Unsupported audio format: ${file.mimetype}, ${ext || 'no extension'}`
    ));
  },
});

// ------------------------------------------------------------
// HEALTH CHECK
// ------------------------------------------------------------

app.get('/', (req, res) => {
  res.send('Whisper Shield Backend Running');
});

app.get('/health', (req, res) => {
  res.status(200).json({
    status: 'OK',
    service: 'whisper-shield-backend',
    uptimeSeconds: Math.floor(process.uptime()),
    timestamp: new Date().toISOString(),
  });
});

// ------------------------------------------------------------
// SOS ALERT
// ------------------------------------------------------------

app.post('/api/trigger', (req, res) => {
  const body = req.body;

  if (
    !body ||
    typeof body !== 'object' ||
    Array.isArray(body)
  ) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'Invalid SOS data.',
    });
  }

  const alertId = Date.now();
  const incidentId =
    typeof body.incidentId === 'string' && body.incidentId.trim().length > 0
      ? body.incidentId.trim()
      : null;
  const triggerTimestamp =
    typeof body.timestamp === 'string' && body.timestamp.trim().length > 0
      ? body.timestamp
      : new Date().toISOString();

  const alert = {
    ...body,
    alertId,
    ...(incidentId ? { incidentId } : {}),
  };

  if (incidentId) {
    const initialPoint = normalizeLocation(alert.location, triggerTimestamp);
    incidents.set(incidentId, {
      incidentId,
      alertId,
      triggerType: alert.triggerType ?? null,
      location: initialPoint ?? (alert.location ?? null),
      timestamp: triggerTimestamp,
      status: 'active',
      locationHistory: initialPoint ? [initialPoint] : [],
      lastLocation: initialPoint ?? (alert.location ?? null),
      lastUpdatedAt: triggerTimestamp,
      // Acknowledgement ("I am coming" button on the tracking page).
      acknowledged: false,
      acknowledgedAt: null,
      acknowledgedBy: null,
    });
  }

  console.log('SOS TRIGGER RECEIVED', {
    alertId,
    incidentId,
    triggerType: alert.triggerType,
    location: alert.location ?? null,
    timestamp: alert.timestamp,
  });

  io.emit('sos-alert', alert);

  return res.status(200).json({
    status: 'OK',
    message: 'SOS alert broadcast.',
    alertId,
    incidentId,
  });
});

// ------------------------------------------------------------
// GET INCIDENT JSON & LIVE TRACKING HTML PAGE
// ------------------------------------------------------------

app.get('/api/incident/:incidentId', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
    });
  }

  return res.status(200).json(ensureAckFields(incident));
});

// ------------------------------------------------------------
// SOS ACKNOWLEDGEMENT ("✓ Main aa raha hoon / I am coming")
//   POST /api/incidents/:incidentId/acknowledge -> record (works only once)
//   GET  /api/incidents/:incidentId/acknowledge -> current status (app polls)
// ------------------------------------------------------------

function ensureAckFields(incident) {
  if (incident.acknowledged === undefined) incident.acknowledged = false;
  if (incident.acknowledgedAt === undefined) incident.acknowledgedAt = null;
  if (incident.acknowledgedBy === undefined) incident.acknowledgedBy = null;
  return incident;
}

app.post('/api/incidents/:incidentId/acknowledge', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
      incidentId,
    });
  }

  ensureAckFields(incident);

  // The button works ONLY once: a repeat tap is a no-op that simply reports the
  // original acknowledgement (keeps the first timestamp).
  if (incident.acknowledged) {
    return res.status(200).json({
      status: 'OK',
      incidentId,
      acknowledged: true,
      acknowledgedAt: incident.acknowledgedAt,
      acknowledgedBy: incident.acknowledgedBy,
      alreadyAcknowledged: true,
    });
  }

  const rawName =
    req.body && typeof req.body.name === 'string' ? req.body.name.trim() : '';
  const acknowledgedBy = rawName.length > 0 ? rawName.slice(0, 60) : null;

  incident.acknowledged = true;
  incident.acknowledgedAt = new Date().toISOString();
  incident.acknowledgedBy = acknowledgedBy;

  console.log('SOS ACKNOWLEDGED', {
    incidentId,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy,
  });

  // Tell the app immediately so it can stop the reminder SMS loop.
  io.emit('sos-acknowledged', {
    incidentId,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy,
  });

  return res.status(200).json({
    status: 'OK',
    incidentId,
    acknowledged: true,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy,
    alreadyAcknowledged: false,
  });
});

app.get('/api/incidents/:incidentId/acknowledge', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
      incidentId,
    });
  }

  ensureAckFields(incident);

  return res.status(200).json({
    incidentId,
    acknowledged: incident.acknowledged === true,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy: incident.acknowledgedBy,
  });
});

app.get('/track/:incidentId', (req, res) => {
  const incidentId = req.params.incidentId;
  const safeId = escapeHtml(incidentId);
  const encodedId = JSON.stringify(encodeURIComponent(incidentId));

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Whisper Shield Live Tracking - ${safeId}</title>
  <style>
    body { font-family: system-ui, -apple-system, sans-serif; margin: 0; padding: 24px; background: #160909; color: #f5f5f5; }
    .card { max-width: 480px; margin: 0 auto; background: #261414; border: 1px solid #4a2828; border-radius: 16px; padding: 20px; }
    h1 { font-size: 20px; margin: 0 0 6px; }
    .muted { color: #c7b8b8; font-size: 13px; margin: 0 0 18px; }
    .row { display: flex; justify-content: space-between; padding: 10px 0; border-bottom: 1px solid #3a1f1f; gap: 12px; }
    .label { color: #c7b8b8; font-size: 14px; }
    .value { font-weight: 600; font-size: 14px; text-align: right; word-break: break-all; }
    .badge { display: inline-block; padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 700; text-transform: uppercase; }
    .active { background: #dc2626; color: #fff; }
    .ended { background: #374151; color: #e5e7eb; }
    .unknown { background: #92400e; color: #fef3c7; }
    a.btn { display: block; margin-top: 20px; text-align: center; padding: 12px; border-radius: 10px; background: #7c4dff; color: #fff; text-decoration: none; font-weight: 600; }
    a.btn.disabled { background: #4b5563; pointer-events: none; }
    button.ack { display: block; width: 100%; margin-top: 20px; padding: 20px 12px; border: 0; border-radius: 14px; background: #16a34a; color: #fff; font-size: 18px; font-weight: 800; cursor: pointer; }
    button.ack:disabled { background: #4b5563; cursor: default; }
    .ack-done { margin-top: 18px; padding: 16px; border-radius: 12px; background: #14532d; border: 1px solid #16a34a; color: #dcfce7; font-weight: 700; text-align: center; }
    .ack-done.hidden { display: none; }
    #mapWrap { position: relative; margin: 4px 0 18px; }
    #map { height: 300px; width: 100%; border-radius: 14px; background: #1b0f0f; }
    .follow { position: absolute; right: 10px; bottom: 10px; z-index: 1000; padding: 8px 12px; border: 0; border-radius: 999px; background: #7c4dff; color: #fff; font-size: 13px; font-weight: 700; cursor: pointer; box-shadow: 0 2px 8px rgba(0,0,0,0.45); }
    .follow.off { background: #4b5563; }
    .footer { margin-top: 14px; font-size: 12px; color: #a89999; text-align: center; }
  </style>
  <link rel="stylesheet" href="https://unpkg.com/leaflet@1.9.4/dist/leaflet.css" />
</head>
<body>
  <div class="card">
    <h1>Whisper Shield Live Tracking</h1>
    <p class="muted">Incident: ${safeId}</p>
    <div id="mapWrap">
      <div id="map"></div>
      <button id="followBtn" class="follow">Follow / Follow karo</button>
    </div>
    <div class="row">
      <span class="label">Status</span>
      <span class="value"><span id="status" class="badge unknown">Loading...</span></span>
    </div>
    <div class="row">
      <span class="label">Last Updated</span>
      <span class="value" id="updated">-</span>
    </div>
    <div class="row">
      <span class="label">Latitude</span>
      <span class="value" id="lat">-</span>
    </div>
    <div class="row">
      <span class="label">Longitude</span>
      <span class="value" id="lng">-</span>
    </div>
    <div class="row">
      <span class="label">Updates Recorded</span>
      <span class="value" id="count">-</span>
    </div>
    <a id="mapsLink" class="btn disabled" href="#" target="_blank" rel="noopener noreferrer">Open in Google Maps</a>
    <button id="ackBtn" class="ack">&#10003; Main aa raha hoon / I am coming</button>
    <div id="ackDone" class="ack-done hidden">
      Dhanyavaad. Ab reminder band ho gaya. / Thank you. Reminders stopped.
    </div>
    <div class="footer" id="note">Auto-refreshes every 10 seconds.</div>
  </div>
  <script src="https://unpkg.com/leaflet@1.9.4/dist/leaflet.js"></script>
  <script src="/socket.io/socket.io.js"></script>
  <script>
    const encodedIncidentId = ${encodedId};
    const incidentId = decodeURIComponent(encodedIncidentId);
    const apiUrl = '/api/incident/' + encodedIncidentId;

    const ackBtn = document.getElementById('ackBtn');
    const ackDone = document.getElementById('ackDone');

    // Shows the "thank you" state and hides/disables the button. Safe to call
    // repeatedly (e.g. from the 10s refresh or a socket event).
    function applyAck(data) {
      ackBtn.style.display = 'none';
      ackBtn.disabled = true;
      ackDone.classList.remove('hidden');
      if (data && data.acknowledgedAt) {
        ackDone.textContent =
          'Dhanyavaad. Ab reminder band ho gaya. / Thank you. Reminders stopped. (' +
          new Date(data.acknowledgedAt).toLocaleString() + ')';
      }
    }

    // The button works only ONCE. The backend also ignores repeat taps.
    ackBtn.addEventListener('click', async () => {
      ackBtn.disabled = true;
      const note = document.getElementById('note');
      try {
        const res = await fetch(
          '/api/incidents/' + encodedIncidentId + '/acknowledge',
          {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({}),
          }
        );
        const data = await res.json().catch(() => ({}));
        if (res.ok) {
          applyAck(data);
        } else {
          ackBtn.disabled = false;
          note.textContent =
            'Could not record acknowledgement (HTTP ' + res.status + '). Please try again.';
        }
      } catch (err) {
        ackBtn.disabled = false;
        note.textContent = 'Network error. Please try again.';
      }
    });

    function setBadge(text, cls) {
      const el = document.getElementById('status');
      el.textContent = text;
      el.className = 'badge ' + cls;
    }

    function applyLocation(loc, lastUpdatedAt, historyLength) {
      if (lastUpdatedAt) {
        document.getElementById('updated').textContent = new Date(lastUpdatedAt).toLocaleString();
      }
      const link = document.getElementById('mapsLink');
      if (loc && typeof loc.lat === 'number' && typeof loc.lng === 'number') {
        document.getElementById('lat').textContent = loc.lat.toFixed(6);
        document.getElementById('lng').textContent = loc.lng.toFixed(6);
        link.href = 'https://www.google.com/maps/search/?api=1&query=' + loc.lat + ',' + loc.lng;
        link.classList.remove('disabled');
      } else {
        document.getElementById('lat').textContent = 'Unavailable';
        document.getElementById('lng').textContent = 'Unavailable';
        link.href = '#';
        link.classList.add('disabled');
      }
      if (typeof historyLength === 'number') {
        document.getElementById('count').textContent = historyLength;
      }
    }

    // ---------- Smooth live map (WhatsApp-style marker animation) ----------
    const ANIM_MS = 9000;   // each hop animates over 9 seconds
    let map = null;
    let marker = null;
    let accCircle = null;
    let trailLine = null;
    let mapReady = false;
    let follow = true;      // auto-follow until the user drags the map
    let currentPos = null;  // { lat, lng } currently drawn (animated) position
    let lastTarget = null;  // last requested target (dedupe repeats)
    let animRaf = null;     // active requestAnimationFrame handle
    let lastTrailAt = 0;
    let seeded = false;

    function easeInOut(t) {
      return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
    }

    function setFollowButton() {
      const b = document.getElementById('followBtn');
      if (!b) return;
      b.textContent = follow
        ? 'Following / Follow ho raha hai'
        : 'Follow / Follow karo';
      b.className = follow ? 'follow' : 'follow off';
    }

    function initMap() {
      if (typeof L === 'undefined') return;  // CDN blocked -> page still works
      map = L.map('map', { zoomControl: true });
      L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
        maxZoom: 19,
        attribution: '&copy; OpenStreetMap contributors',
      }).addTo(map);
      map.setView([20.5937, 78.9629], 4);    // India, until the first fix
      trailLine = L.polyline([], {
        color: '#7c4dff', weight: 3, opacity: 0.55,
      }).addTo(map);
      map.on('dragstart', () => { follow = false; setFollowButton(); });
      mapReady = true;
      setFollowButton();
    }

    document.getElementById('followBtn').addEventListener('click', () => {
      follow = true;
      setFollowButton();
      if (mapReady && currentPos) {
        map.setView(
          [currentPos.lat, currentPos.lng],
          Math.max(map.getZoom(), 16)
        );
      }
    });

    function drawMarkerAt(lat, lng, accuracy) {
      if (!mapReady) return;
      const ll = [lat, lng];
      if (!marker) {
        marker = L.circleMarker(ll, {
          radius: 7, color: '#ffffff', weight: 3,
          fillColor: '#dc2626', fillOpacity: 1,
        }).addTo(map);
      } else {
        marker.setLatLng(ll);
      }
      // Accuracy circle (when reported) moves with the marker.
      if (typeof accuracy === 'number' && accuracy > 0) {
        if (!accCircle) {
          accCircle = L.circle(ll, {
            radius: accuracy, color: '#dc2626', weight: 1,
            fillColor: '#dc2626', fillOpacity: 0.12,
          }).addTo(map);
        } else {
          accCircle.setLatLng(ll);
          accCircle.setRadius(accuracy);
        }
      }
    }

    function pushTrail(lat, lng, force) {
      if (!mapReady || !trailLine) return;
      const now = performance.now();
      if (!force && now - lastTrailAt < 300) return;  // throttle trail points
      lastTrailAt = now;
      trailLine.addLatLng([lat, lng]);
    }

    function stopAnim() {
      if (animRaf) { cancelAnimationFrame(animRaf); animRaf = null; }
    }

    function animateTo(lat, lng, accuracy) {
      if (!mapReady) return;

      // First fix: place the marker directly, no animation.
      if (!currentPos) {
        currentPos = { lat, lng };
        lastTarget = { lat, lng };
        seeded = true;
        drawMarkerAt(lat, lng, accuracy);
        pushTrail(lat, lng, true);
        map.setView([lat, lng], 16);
        return;
      }

      // Start from the CURRENT animated position, so a tick arriving
      // mid-animation continues smoothly from where the marker is now.
      const from = { lat: currentPos.lat, lng: currentPos.lng };
      const to = { lat, lng };
      lastTarget = to;
      stopAnim();
      const start = performance.now();

      function step(now) {
        const t = Math.min(1, (now - start) / ANIM_MS);
        const e = easeInOut(t);
        const lat2 = from.lat + (to.lat - from.lat) * e;
        const lng2 = from.lng + (to.lng - from.lng) * e;
        currentPos = { lat: lat2, lng: lng2 };
        drawMarkerAt(lat2, lng2, accuracy);
        pushTrail(lat2, lng2, false);
        if (follow) map.panTo([lat2, lng2], { animate: false });
        if (t < 1) {
          animRaf = requestAnimationFrame(step);
        } else {
          animRaf = null;
          pushTrail(to.lat, to.lng, true);
        }
      }
      animRaf = requestAnimationFrame(step);
    }

    function handleLocation(loc, accuracyOverride) {
      if (!mapReady || !loc) return;
      if (typeof loc.lat !== 'number' || typeof loc.lng !== 'number') return;
      // Dedupe so the 10s polling never re-animates an unchanged position.
      if (lastTarget &&
          Math.abs(lastTarget.lat - loc.lat) < 1e-7 &&
          Math.abs(lastTarget.lng - loc.lng) < 1e-7) {
        return;
      }
      const accuracy = typeof accuracyOverride === 'number'
        ? accuracyOverride
        : (typeof loc.accuracy === 'number' ? loc.accuracy : null);
      animateTo(loc.lat, loc.lng, accuracy);
    }

    // Seed marker + trail from stored history (no animation) so a fresh page
    // load immediately shows the path travelled so far.
    function seedFromHistory(history) {
      if (seeded || !mapReady || !Array.isArray(history) || history.length === 0) {
        return;
      }
      const pts = history
        .filter((p) => p && typeof p.lat === 'number' && typeof p.lng === 'number')
        .map((p) => [p.lat, p.lng]);
      if (pts.length === 0) return;
      seeded = true;
      trailLine.setLatLngs(pts);
      const last = history[history.length - 1];
      const acc = typeof last.accuracy === 'number' ? last.accuracy : null;
      currentPos = { lat: last.lat, lng: last.lng };
      lastTarget = { lat: last.lat, lng: last.lng };
      drawMarkerAt(last.lat, last.lng, acc);
      map.setView([last.lat, last.lng], 16);
    }

    initMap();

    async function refresh() {
      const note = document.getElementById('note');
      try {
        const res = await fetch(apiUrl, { cache: 'no-store' });
        if (res.status === 404) {
          setBadge('Not Found', 'unknown');
          note.textContent = 'Incident not found yet. Retrying every 10 seconds.';
          return;
        }
        if (!res.ok) {
          note.textContent = 'Error loading incident (HTTP ' + res.status + '). Retrying...';
          return;
        }
        const data = await res.json();
        const status = data.status === 'ended' ? 'ended' : 'active';
        setBadge(status, status);
        applyLocation(
          data.lastLocation || data.location,
          data.lastUpdatedAt,
          Array.isArray(data.locationHistory) ? data.locationHistory.length : 0
        );
        // Map: seed from history (no animation) the first time, then keep the
        // marker animated as new positions arrive.
        seedFromHistory(data.locationHistory);
        handleLocation(data.lastLocation || data.location);
        // Reflect an acknowledgement that happened earlier (or on another phone).
        if (data.acknowledged) {
          applyAck({ acknowledgedAt: data.acknowledgedAt });
        }
        note.textContent = 'Last checked: ' + new Date().toLocaleTimeString() + ' (auto-refreshes every 10s)';
      } catch (err) {
        note.textContent = 'Network error. Retrying in 10 seconds...';
      }
    }

    refresh();
    setInterval(refresh, 10000);

    // Phase 2: live location updates over Socket.IO (no page refresh needed).
    try {
      const socket = io();
      socket.on('sos-location-update', (data) => {
        if (!data || data.incidentId !== incidentId || !data.location) return;
        setBadge('active', 'active');
        applyLocation(data.location, data.timestamp);
        handleLocation(data.location);
        document.getElementById('note').textContent =
          'Live update received ' + new Date().toLocaleTimeString();
      });
      socket.on('sos-acknowledged', (data) => {
        if (!data || data.incidentId !== incidentId) return;
        applyAck(data);
      });
    } catch (err) {
      // Socket.IO unavailable — the 10s polling above still keeps it fresh.
    }
  </script>
</body>
</html>`;

  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  return res.status(200).send(html);
});

// ------------------------------------------------------------
// LIVE LOCATION UPDATES (EVERY 30 SECONDS DURING ACTIVE SOS)
// ------------------------------------------------------------

app.post('/api/location-update', (req, res) => {
  const body = req.body;

  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'Invalid location update payload.',
    });
  }

  const incidentId =
    typeof body.incidentId === 'string' && body.incidentId.trim().length > 0
      ? body.incidentId.trim()
      : null;

  const location = body.location;

  if (
    !incidentId ||
    !location ||
    typeof location !== 'object' ||
    typeof location.lat !== 'number' ||
    typeof location.lng !== 'number'
  ) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'incidentId and valid numeric location { lat, lng } are required.',
    });
  }

  const update = {
    incidentId,
    alertId: body.alertId ?? null,
    location: {
      lat: location.lat,
      lng: location.lng,
      accuracy: typeof location.accuracy === 'number' ? location.accuracy : null,
    },
    timestamp:
      typeof body.timestamp === 'string' && body.timestamp.trim().length > 0
        ? body.timestamp
        : new Date().toISOString(),
  };

  console.log('SOS LOCATION UPDATE RECEIVED', update);

  recordLocationUpdate(update);

  io.emit('sos-location-update', update);

  return res.status(200).json({
    status: 'OK',
    message: 'Live location update received.',
    incidentId: update.incidentId,
  });
});

// ------------------------------------------------------------
// PHASE 2: LIVE LOCATION (REST)
//   POST /api/location/update          -> store + broadcast a GPS tick
//   GET  /api/incidents/:id/location   -> latest location for an incident
// ------------------------------------------------------------

app.post('/api/location/update', (req, res) => {
  const body = req.body;

  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'Invalid location update payload.',
    });
  }

  const incidentId =
    typeof body.incidentId === 'string' && body.incidentId.trim().length > 0
      ? body.incidentId.trim()
      : null;

  // Accept a flat { lat, lng } body, or a nested { location: { lat, lng } }.
  const source =
    body.location && typeof body.location === 'object' ? body.location : body;

  const lat = Number(source.lat);
  const lng = Number(source.lng);

  if (!incidentId || !Number.isFinite(lat) || !Number.isFinite(lng)) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'incidentId and numeric lat/lng are required.',
    });
  }

  const accuracy =
    typeof source.accuracy === 'number' && Number.isFinite(source.accuracy)
      ? source.accuracy
      : null;

  const timestamp =
    typeof body.timestamp === 'string' && body.timestamp.trim().length > 0
      ? body.timestamp
      : new Date().toISOString();

  const update = {
    incidentId,
    alertId: body.alertId ?? null,
    location: { lat, lng, accuracy },
    timestamp,
  };

  console.log('LIVE LOCATION UPDATE (REST) RECEIVED', update);

  // Store latest location and append to the incident record.
  recordLocationUpdate(update);

  // Broadcast to /track/:incidentId viewers over the existing Socket.IO server.
  io.emit('sos-location-update', update);

  return res.status(200).json({
    status: 'OK',
    message: 'Live location update stored.',
    incidentId,
    location: update.location,
    timestamp,
  });
});

app.get('/api/incidents/:incidentId/location', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
    });
  }

  return res.status(200).json({
    incidentId,
    status: incident.status,
    location: incident.lastLocation ?? incident.location ?? null,
    lastUpdatedAt: incident.lastUpdatedAt ?? incident.timestamp ?? null,
  });
});

// ------------------------------------------------------------
// AUDIO UPLOAD
// ------------------------------------------------------------

app.post('/api/upload-audio', (req, res, next) => {
  // This message appears as soon as the upload route is reached.
  console.log('\nAUDIO UPLOAD REQUEST RECEIVED');

  console.log('Request content type:', req.headers['content-type']);

  upload.single('audio')(req, res, (err) => {
    if (err) {
      console.error('AUDIO UPLOAD ERROR:', err.message);
      return next(err);
    }

    if (!req.file) {
      console.error('AUDIO UPLOAD FAILED: No file received.');

      return res.status(400).json({
        status: 'ERROR',
        message: 'No audio file received.',
      });
    }

    const alertId = req.body.alertId;

    if (
      typeof alertId !== 'string' ||
      alertId.trim().length === 0 ||
      alertId.length > 128
    ) {
      console.error(
        'AUDIO UPLOAD FAILED: Missing or invalid alertId.',
        { receivedAlertId: alertId }
      );

      fs.unlink(req.file.path, (unlinkError) => {
        if (unlinkError) {
          console.error(
            'Could not remove invalid upload:',
            unlinkError.message
          );
        }
      });

      return res.status(400).json({
        status: 'ERROR',
        message: 'Missing or invalid alertId.',
      });
    }

    const incidentId =
      typeof req.body.incidentId === 'string' &&
      req.body.incidentId.trim().length > 0
        ? req.body.incidentId.trim()
        : null;

    const audioUrl = `/uploads/${req.file.filename}`;

    // Attach the recording to the matching incident so it can be looked up
    // later via GET /api/incidents/:incidentId/audio.
    if (incidentId && incidents.has(incidentId)) {
      const incident = incidents.get(incidentId);
      incident.audioFilename = req.file.filename;
      incident.audioUrl = audioUrl;
      incident.audioSize = req.file.size;
      incident.audioUploadedAt = new Date().toISOString();
    }

    console.log('AUDIO SAVED SUCCESSFULLY', {
      alertId,
      incidentId,
      filename: req.file.filename,
      audioUrl,
      size: req.file.size,
      path: req.file.path,
    });

    return res.status(201).json({
      status: 'OK',
      message: 'Audio saved successfully.',
      uploaded: true,
      alertId,
      incidentId,
      filename: req.file.filename,
      audioUrl,
      size: req.file.size,
    });
  });
});

// ------------------------------------------------------------
// GET INCIDENT AUDIO (filename + playable URL)
// ------------------------------------------------------------

app.get('/api/incidents/:incidentId/audio', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident || !incident.audioFilename) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'No audio found for this incident.',
      incidentId,
    });
  }

  return res.status(200).json({
    incidentId,
    audioUrl: incident.audioUrl || `/uploads/${incident.audioFilename}`,
    filename: incident.audioFilename,
  });
});

// ------------------------------------------------------------
// ERROR HANDLER
// ------------------------------------------------------------

app.use((err, req, res, next) => {
  if (res.headersSent) {
    return next(err);
  }

  if (err instanceof multer.MulterError) {
    const tooLarge = err.code === 'LIMIT_FILE_SIZE';

    console.error('MULTER ERROR:', err.code, err.message);

    return res.status(tooLarge ? 413 : 400).json({
      status: 'ERROR',
      message: tooLarge
        ? 'Audio exceeds the 10 MB limit.'
        : `Invalid upload: ${err.message}`,
    });
  }

  if (err) {
    console.error('SERVER ERROR:', err.message);

    return res.status(400).json({
      status: 'ERROR',
      message: err.message || 'Request failed.',
    });
  }

  next();
});

// ------------------------------------------------------------
// SOCKET.IO CONNECTIONS
// ------------------------------------------------------------

io.on('connection', (socket) => {
  console.log('Client connected:', socket.id);

  socket.on('sos-location-update', (data) => {
    if (!data || typeof data !== 'object') {
      return;
    }

    recordLocationUpdate({
      incidentId: data.incidentId,
      alertId: data.alertId,
      location: data.location,
      timestamp: data.timestamp,
    });

    console.log('SOCKET LOCATION UPDATE:', {
      incidentId: data.incidentId ?? null,
      alertId: data.alertId ?? null,
      location: data.location ?? null,
      timestamp: data.timestamp ?? null,
    });

    socket.broadcast.emit('sos-location-update', data);
  });

  socket.on('sos-ended', (data) => {
    const incidentId =
      typeof data?.incidentId === 'string' && data.incidentId.trim().length > 0
        ? data.incidentId.trim()
        : null;

    if (incidentId && incidents.has(incidentId)) {
      const incident = incidents.get(incidentId);
      incident.status = 'ended';
      incident.lastUpdatedAt =
        typeof data?.timestamp === 'string' && data.timestamp.trim().length > 0
          ? data.timestamp
          : new Date().toISOString();
    }

    console.log('SOCKET SOS ENDED:', {
      incidentId: data?.incidentId ?? null,
      alertId: data?.alertId ?? null,
      timestamp: data?.timestamp ?? null,
    });

    socket.broadcast.emit('sos-ended', data ?? {});
  });

  socket.on('disconnect', (reason) => {
    console.log('Client disconnected:', socket.id, 'Reason:', reason);
  });
});

// ------------------------------------------------------------
// START SERVER
// ------------------------------------------------------------

server.listen(PORT, '0.0.0.0', () => {
  console.log(`Whisper Shield backend running on port ${PORT}`);
  console.log(`Audio storage folder: ${UPLOAD_DIR}`);
});
