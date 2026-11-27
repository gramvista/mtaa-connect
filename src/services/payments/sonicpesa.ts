import 'server-only';
import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import { z } from 'zod';
import { createAdminClient } from '@/lib/supabase/admin';
import type { PaymentProvider, PaymentRequest, VerifiedPayment } from './types';
import { parseSonicPesaConfig } from './sonicpesa-config';

type AttemptStatus = 'processing' | 'failed' | 'successful';
type AttemptStore = {
  prepare(paymentId: string): Promise<string>;
  latest(paymentId: string): Promise<string | null>;
  findPayment(orderId: string): Promise<string>;
  map(paymentId: string, oldReference: string, newReference: string): Promise<void>;
  record(paymentId: string, orderId: string, transactionId: string | null, status: AttemptStatus): Promise<void>;
};
type Fetcher = typeof fetch;
const amount = z.union([z.number().int().positive(), z.string().regex(/^\d+$/).transform(Number)]);
const order = z.object({ order_id: z.string().min(1).max(120), amount, currency: z.literal('TZS'), status: z.string().optional(), payment_status: z.string().optional(), transid: z.string().nullable().optional() }).passthrough();
const response = z.object({ status: z.literal('success'), data: order }).passthrough();

function defaultStore(): AttemptStore {
  return {
    async prepare(paymentId) {
      const { data, error } = await createAdminClient().rpc('prepare_payment_attempt', { p_payment: paymentId, p_provider: 'sonicpesa' });
      if (error) throw new Error('Unable to prepare SonicPesa payment');
      return z.string().min(1).max(120).parse(data);
    },
    async latest(paymentId) {
      const { data, error } = await createAdminClient().rpc('latest_payment_attempt', { p_payment: paymentId, p_provider: 'sonicpesa' });
      if (error) throw new Error('Unable to find latest SonicPesa attempt');
      return z.string().min(1).max(120).nullable().parse(data);
    },
    async findPayment(orderId) {
      const { data, error } = await createAdminClient().rpc('payment_for_order_reference', { p_provider: 'sonicpesa', p_order_reference: orderId });
      if (error) throw new Error('Unable to map SonicPesa order');
      return z.uuid().parse(data);
    },
    async map(paymentId, oldReference, newReference) {
      const { error } = await createAdminClient().rpc('map_payment_attempt', { p_payment: paymentId, p_provider: 'sonicpesa', p_old_reference: oldReference, p_new_reference: newReference });
      if (error) throw new Error('Unable to map SonicPesa order');
    },
    async record(paymentId, orderId, transactionId, status) {
      const { error } = await createAdminClient().rpc('record_payment_attempt', { p_payment: paymentId, p_provider: 'sonicpesa', p_order_reference: orderId, p_transaction_id: transactionId, p_status: status });
      if (error) throw new Error('Unable to save SonicPesa payment status');
    },
  };
}

export function verifySonicPesaSignature(secret: string, rawBody: string, signature: string | null) {
  if (!signature || !/^[a-f0-9]{64}$/i.test(signature)) throw new Error('Invalid SonicPesa signature');
  const expected = createHmac('sha256', secret).update(rawBody).digest();
  const received = Buffer.from(signature, 'hex');
  if (received.length !== expected.length || !timingSafeEqual(received, expected)) throw new Error('Invalid SonicPesa signature');
}

export function sonicPesaProvider(options: { env?: Record<string, unknown>; fetcher?: Fetcher; store?: AttemptStore } = {}): PaymentProvider {
  const config = parseSonicPesaConfig(options.env ?? process.env);
  const fetcher = options.fetcher ?? fetch;
  const store = options.store ?? defaultStore();

  async function api(path: string, payload: object) {
    let res: Response;
    try {
      res = await fetcher(`${config.SONICPESA_API_BASE_URL}${path}`, {
        method: 'POST', headers: { 'content-type': 'application/json', 'x-api-key': config.SONICPESA_API_KEY, 'x-api-secret': config.SONICPESA_API_SECRET },
        body: JSON.stringify(payload), cache: 'no-store', signal: AbortSignal.timeout(25_000),
      });
    } catch (error) {
      console.error('SonicPesa API transport failed', {
        path,
        error: error instanceof Error && error.name === 'TimeoutError' ? 'timeout' : 'network',
      });
      throw new Error('SonicPesa request failed');
    }
    if (!res.ok) {
      console.error('SonicPesa API rejected request', { path, status: res.status });
      throw new Error('SonicPesa request failed');
    }
    const raw = await res.text();
    if (raw.length > 65_536) {
      console.error('SonicPesa API response too large', { path });
      throw new Error('SonicPesa response too large');
    }
    let parsed: unknown;
    try { parsed = JSON.parse(raw); } catch {
      console.error('SonicPesa API returned invalid JSON', { path });
      throw new Error('Invalid SonicPesa response');
    }
    const result = response.safeParse(parsed);
    if (!result.success) {
      const bodyStatus = typeof parsed === 'object' && parsed !== null && 'status' in parsed && typeof parsed.status === 'string'
        ? parsed.status.slice(0, 30)
        : 'missing';
      console.error('SonicPesa API response shape rejected', {
        path,
        status: bodyStatus,
        fields: [...new Set(result.error.issues.map(issue => issue.path.join('.')))],
      });
      throw new Error('Invalid SonicPesa response');
    }
    return result.data.data;
  }

  async function verified(paymentId: string, orderId: string, expectedAmount: number): Promise<VerifiedPayment | null> {
    const result = await api('/payment/order_status', { order_id: orderId });
    const status = (result.payment_status || result.status || '').toUpperCase();
    if (['PENDING', 'INPROGRESS'].includes(status)) { await store.record(paymentId, orderId, result.transid ?? null, 'processing'); return null; }
    if (['CANCELLED', 'USERCANCELLED', 'REJECTED', 'FAILED'].includes(status)) { await store.record(paymentId, orderId, result.transid ?? null, 'failed'); return null; }
    if (status !== 'SUCCESS' || result.amount !== expectedAmount || result.currency !== 'TZS' || !result.transid) throw new Error('SonicPesa payment verification failed');
    await store.record(paymentId, orderId, result.transid, 'successful');
    return { eventId: `sp:${createHash('sha256').update(orderId + ':' + result.transid).digest('hex')}`, paymentId, providerReference: result.transid, amount: result.amount, currency: 'TZS' };
  }

  return {
    name: 'sonicpesa',
    async initiate(request: PaymentRequest) {
      if (!/^\+?255[67]\d{8}$/.test(request.phone)) throw new Error('Invalid SonicPesa phone number');
      let localReference = await store.prepare(request.id);
      // SonicPesa creates order IDs itself and its API does not document an
      // idempotency key. Reuse a mapped order on retried browser submissions.
      if (!/^MCSP[0-9A-F]{32}\d{2}$/.test(localReference)) {
        const existing = await api('/payment/order_status', { order_id: localReference });
        const status = (existing.payment_status || existing.status || '').toUpperCase();
        if (!['CANCELLED','USERCANCELLED','REJECTED','FAILED'].includes(status)) {
          await store.record(request.id, localReference, existing.transid ?? null, status === 'SUCCESS' ? 'successful' : 'processing');
          return { reference: localReference, status: 'pending' as const };
        }
        await store.record(request.id, localReference, existing.transid ?? null, 'failed');
        localReference = await store.prepare(request.id);
      }
      const phone = request.phone.replace(/^\+/, '');
      const created = await api('/payment/create_order', {
        buyer_name: request.name || 'Mtaa Connect member',
        buyer_phone: phone,
        amount: request.amount,
        currency: request.currency,
      });
      if (created.amount !== request.amount || created.currency !== request.currency) throw new Error('SonicPesa order amount mismatch');
      const orderId = created.order_id;
      await store.map(request.id, localReference, orderId);
      await store.record(request.id, orderId, created.transid ?? null, 'processing');
      return { reference: orderId, status: 'pending' as const };
    },
    async verifyWebhook(rawBody, headers) {
      verifySonicPesaSignature(config.SONICPESA_API_SECRET, rawBody, headers.get('x-sonicpesa-signature'));
      const hook = z.object({ event: z.string().min(1).max(80), order_id: z.string().min(1).max(120), amount, currency: z.literal('TZS').optional(), status: z.string(), transid: z.string().nullable().optional() }).passthrough().parse(JSON.parse(rawBody));
      if (!['payment.success', 'payment.completed'].includes(hook.event) || hook.status.toUpperCase() !== 'SUCCESS') return null;
      const paymentId = await store.findPayment(hook.order_id);
      const payment = await verified(paymentId, hook.order_id, hook.amount);
      if (!payment || payment.amount !== hook.amount || (hook.transid && payment.providerReference !== hook.transid)) throw new Error('SonicPesa callback does not match verified order');
      return payment;
    },
    async reconcile(paymentId) {
      const orderId = await store.latest(paymentId);
      if (!orderId) return { status: 'pending' as const };
      // The order amount is checked against the locally stored payment before status reconciliation.
      const { data, error } = await createAdminClient().from('payments').select('amount').eq('id', paymentId).single();
      if (error || !data) throw new Error('SonicPesa payment not found');
      const payment = await verified(paymentId, orderId, data.amount);
      if (payment) return { status: 'successful' as const, payment };
      const latest = await api('/payment/order_status', { order_id: orderId });
      const status = (latest.payment_status || latest.status || '').toUpperCase();
      return ['CANCELLED', 'USERCANCELLED', 'REJECTED', 'FAILED'].includes(status) ? { status: 'failed' as const, reason: 'rejected' as const } : { status: 'pending' as const };
    },
  };
}
