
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

  const alert = {
    ...body,
    alertId,
    ...(incidentId ? { incidentId } : {}),
  };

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

  io.emit('sos-location-update', update);

  return res.status(200).json({
    status: 'OK',
    message: 'Live location update received.',
    incidentId: update.incidentId,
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

    console.log('AUDIO SAVED SUCCESSFULLY', {
      alertId,
      incidentId,
      filename: req.file.filename,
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
      size: req.file.size,
    });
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

    console.log('SOCKET LOCATION UPDATE:', {
      incidentId: data.incidentId ?? null,
      alertId: data.alertId ?? null,
      location: data.location ?? null,
      timestamp: data.timestamp ?? null,
    });

    socket.broadcast.emit('sos-location-update', data);
  });

  socket.on('sos-ended', (data) => {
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
