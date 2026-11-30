import fs from 'node:fs/promises';
import path from 'node:path';
import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3';
import * as mcs from 'node-mcstatus';

const MC_DIR = process.env.MC_DIR || '/home/ec2-user/minecraft';
const MC_HOST = process.env.MC_HOST || '127.0.0.1';
const MC_PORT = Number(process.env.MC_PORT || 25565);
const BUCKET_NAME = process.env.S3_BUCKET || 'pilinescraft-bucket';
const REGION = process.env.AWS_REGION || 'us-east-2';

const s3 = new S3Client({ region: REGION });

// Strips prefixes like "minecraft:diamond_ore" -> "diamond_ore" (keeps the namespace for modded keys)
function cleanKey(key) {
  return key.startsWith('minecraft:') ? key.replace('minecraft:', '') : key;
}

async function buildStatsPayload() {
  const userCacheRaw = await fs.readFile(path.join(MC_DIR, 'usercache.json'), 'utf-8');
  const userCache = JSON.parse(userCacheRaw);
  const uuidToName = Object.fromEntries(userCache.map((u) => [u.uuid, u.name]));

  const statsDir = path.join(MC_DIR, 'world', 'stats');
  const files = await fs.readdir(statsDir);

  const playersData = [];
  // Dynamic registry of every category and metric found along the way
  const catalog = {};

  for (const file of files) {
    if (!file.endsWith('.json')) continue;

    const uuid = file.replace('.json', '');
    const rawStats = await fs.readFile(path.join(statsDir, file), 'utf-8');
    const parsed = JSON.parse(rawStats);
    const rawCategories = parsed.stats || {};

    const normalizedStats = {};

    // Dynamically walk every category and every stat inside it
    for (const [rawCategory, metrics] of Object.entries(rawCategories)) {
      const category = cleanKey(rawCategory);
      normalizedStats[category] = {};

      if (!catalog[category]) {
        catalog[category] = new Set();
      }

      for (const [rawMetric, value] of Object.entries(metrics)) {
        const metric = cleanKey(rawMetric);
        normalizedStats[category][metric] = value;
        catalog[category].add(metric);
      }
    }

    playersData.push({
      uuid,
      name: uuidToName[uuid] || 'Unknown',
      stats: normalizedStats
    });
  }

  // Convert the catalog Sets to sorted Arrays for the JSON output
  const availableStats = Object.fromEntries(
    Object.entries(catalog).map(([cat, set]) => [cat, Array.from(set).sort()])
  );

  return {
    updatedAt: new Date().toISOString(),
    availableStats, // Master list of every stat discovered so far
    players: playersData
  };
}

async function buildStatusPayload() {
  try {
    const status = await mcs.statusJava(MC_HOST, MC_PORT, { timeout: 3000 });

    return {
      updatedAt: new Date().toISOString(),
      online: status.online,
      version: status.version?.name_clean ?? null,
      players: {
        online: status.players?.online ?? 0,
        max: status.players?.max ?? 0,
        list: (status.players?.list ?? []).map((p) => ({
          uuid: p.uuid,
          name: p.name_clean
        }))
      }
    };
  } catch {
    // If the server is stopped or unreachable, report offline cleanly
    return {
      updatedAt: new Date().toISOString(),
      online: false,
      version: null,
      players: {
        online: 0,
        max: 0,
        list: []
      }
    };
  }
}

async function uploadJson(key, data, cacheControl) {
  const command = new PutObjectCommand({
    Bucket: BUCKET_NAME,
    Key: key,
    Body: JSON.stringify(data, null, 2),
    ContentType: 'application/json',
    CacheControl: cacheControl
  });

  await s3.send(command);
}

async function syncAll() {
  try {
    const [statsPayload, statusPayload] = await Promise.all([
      buildStatsPayload(),
      buildStatusPayload()
    ]);

    await Promise.all([
      uploadJson('data/stats.json', statsPayload, 'max-age=300'),
      uploadJson('data/status.json', statusPayload, 'max-age=60')
    ]);

    console.log(
      `[${new Date().toISOString()}] Uploaded data/stats.json and data/status.json (online: ${statusPayload.online}).`
    );
  } catch (error) {
    console.error('Error syncing Minecraft data:', error);
    process.exit(1);
  }
}

syncAll();