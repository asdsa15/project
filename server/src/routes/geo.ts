/**
 * 逆地理编码路由（1.4.5）：客户端 GPS 定位后调用，拿到省 / 市 / 区县短名与展示 label。
 * 鉴权由 app.ts 的全局 onRequest 钩子负责，本文件不重复挂鉴权。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import { reverseGeocode } from '../lib/geo.js';

const reverseGeoBodySchema = z.object({
  lat: z.number().finite().min(-90).max(90),
  lng: z.number().finite().min(-180).max(180),
});

export async function registerGeoRoutes(app: FastifyInstance): Promise<void> {
  app.post('/api/geo/reverse', async (req) => {
    const parsed = reverseGeoBodySchema.safeParse(req.body);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_coords', '经纬度不合法');
    }

    try {
      const result = await reverseGeocode(parsed.data.lat, parsed.data.lng);
      return {
        ok: true,
        province: result.province,
        city: result.city,
        district: result.district,
        label: result.label,
        source: result.source,
      };
    } catch (err) {
      req.log.warn({ err, lat: parsed.data.lat, lng: parsed.data.lng }, '[geo] reverse geocode failed');
      throw new HttpError(502, 'geocode_failed', '暂时无法解析当前位置，请稍后重试或手动选择地区');
    }
  });
}
