import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3';
import * as mcs from 'node-mcstatus';

const MC_HOST = process.env.MC_HOST || '127.0.0.1';
const MC_PORT = Number(process.env.MC_PORT || 25565);
const BUCKET_NAME = process.env.S3_BUCKET || 'pilinescraft-bucket';
const REGION = process.env.AWS_REGION || 'us-east-2';
const STATUS_KEY = 'data/status.json';

const s3 = new S3Client({ region: REGION });

async function getServerStatus() {
  try {
    const status = await mcs.statusJava(MC_HOST, MC_PORT, { timeout: 3000 });

    return {
      online: status.online,
      players: {
        online: status.players?.online ?? 0,
        max: status.players?.max ?? 0,
        list: (status.players?.list ?? []).map((player) => ({
          name: player.name_clean,
          uuid: player.uuid
        }))
      },
      version: status.version?.name_clean ?? null,
      motd: status.motd?.clean ?? status.motd?.raw ?? '',
      updatedAt: new Date().toISOString()
    };
  } catch {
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