import net from 'node:net';
import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3';

const MC_HOST = process.env.MC_HOST || '127.0.0.1';
const MC_PORT = Number(process.env.MC_PORT || 25565);
const BUCKET_NAME = process.env.S3_BUCKET || 'my-bucket';
const REGION = process.env.AWS_REGION || 'us-east-2';
const STATUS_KEY = process.env.STATUS_KEY || 'data/status.json';

const s3 = new S3Client({ region: REGION });

function writeVarInt(value) {
  const bytes = [];
  let num = value >>> 0;
  do {
    let temp = num & 0x7f;
    num >>>= 7;
    if (num !== 0) temp |= 0x80;
    bytes.push(temp);
  } while (num !== 0);
  return Buffer.from(bytes);
}

function readVarInt(buf, offset = 0) {
  let numRead = 0;
  let result = 0;
  let read;
  do {
    if (offset + numRead >= buf.length) {
      throw new Error('Incomplete VarInt');
    }
    read = buf[offset + numRead];
    const value = read & 0x7f;
    result |= value << (7 * numRead);
    numRead++;
    if (numRead > 5) throw new Error('VarInt too big');
  } while ((read & 0x80) !== 0);
  return { value: result, bytesRead: numRead };
}

function createFrame(packetId, dataBuf = Buffer.alloc(0)) {
  const idBuf = writeVarInt(packetId);
  const payload = Buffer.concat([idBuf, dataBuf]);
  return Buffer.concat([writeVarInt(payload.length), payload]);
}

function extractMotd(description) {
  if (!description) return '';
  if (typeof description === 'string') {
    return description.replace(/§[0-9a-fk-or]/gi, '').trim();
  }
  const parts = [];
  if (typeof description.text === 'string') parts.push(description.text);
  if (Array.isArray(description.extra)) {
    for (const item of description.extra) {
      if (typeof item === 'string') parts.push(item);
      else if (item && typeof item.text === 'string') parts.push(item.text);
    }
  }
  return parts.join('').replace(/§[0-9a-fk-or]/gi, '').trim();
}

function pingMinecraftLocal(host, port, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    const socket = net.connect(port, host);
    let buffer = Buffer.alloc(0);
    let settled = false;

    const finish = (err, data) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      if (err) reject(err);
      else resolve(data);
    };

    const timer = setTimeout(() => {
      finish(new Error(`Timeout connecting to ${host}:${port}`));
    }, timeoutMs);

    socket.on('connect', () => {
      const hostBuf = Buffer.from(host, 'utf8');
      const handshakeData = Buffer.concat([
        writeVarInt(47), // Protocol version
        writeVarInt(hostBuf.length),
        hostBuf,
        Buffer.from([(port >> 8) & 0xff, port & 0xff]),
        writeVarInt(1) // Next state: 1 = status
      ]);

      socket.write(createFrame(0x00, handshakeData));
      socket.write(createFrame(0x00));
    });

    socket.on('data', (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      try {
        const packetLen = readVarInt(buffer, 0);
        const totalPacketSize = packetLen.bytesRead + packetLen.value;
        if (buffer.length < totalPacketSize) return;

        const packet = buffer.subarray(packetLen.bytesRead, totalPacketSize);
        const packetId = readVarInt(packet, 0);
        if (packetId.value !== 0x00) return;

        const jsonLen = readVarInt(packet, packetId.bytesRead);
        const jsonStart = packetId.bytesRead + jsonLen.bytesRead;
        const jsonStr = packet.subarray(jsonStart, jsonStart + jsonLen.value).toString('utf8');
        finish(null, JSON.parse(jsonStr));
      } catch {
        // Espera a recibir más bytes si el paquete viene fragmentado
      }
    });

    socket.on('error', (err) => finish(err));
    socket.on('timeout', () => finish(new Error('Socket timeout')));
  });
}

async function getServerStatus() {
  try {
    const raw = await pingMinecraftLocal(MC_HOST, MC_PORT, 3000);
    const sample = Array.isArray(raw.players?.sample) ? raw.players.sample : [];

    return {
      online: true,
      players: {
        online: raw.players?.online ?? 0,
        max: raw.players?.max ?? 0,
        list: sample.map((p) => ({
          name: p.name,
          uuid: p.id
        }))
      },
      version: raw.version?.name ?? null,
      motd: extractMotd(raw.description),
      updatedAt: new Date().toISOString()
    };
  } catch (error) {
    console.error('Error consultando servidor local:', error.message || error);
    return {
      online: false,
      players: {
        online: 0,
        max: 0,
        list: []
      },
      version: null,
      motd: '',
      updatedAt: new Date().toISOString()
    };
  }
}

async function syncStatus() {
  try {
    const payload = await getServerStatus();

    const command = new PutObjectCommand({
      Bucket: BUCKET_NAME,
      Key: STATUS_KEY,
      Body: JSON.stringify(payload, null, 2),
      ContentType: 'application/json',
      CacheControl: 'max-age=60'
    });

    await s3.send(command);
    console.log(
      `[${new Date().toISOString()}] Uploaded ${STATUS_KEY} (online: ${payload.online}, players: ${payload.players.online}/${payload.players.max}).`
    );
  } catch (error) {
    console.error('Error syncing server status:', error);
    process.exit(1);
  }
}

syncStatus();