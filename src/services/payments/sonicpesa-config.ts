import { z } from 'zod';

const schema = z.object({
  SONICPESA_API_BASE_URL: z.string().trim().min(1).transform((value, context) => {
    try {
      const url = new URL(value);
      if (url.protocol !== 'https:' || url.hostname !== 'api.sonicpesa.com' || url.port || url.username || url.password || url.search || url.hash || url.pathname.replace(/\/$/, '') !== '/api/v1') throw new Error();
      return url.toString().replace(/\/$/, '');
    } catch {
      context.addIssue({ code: 'custom', message: 'Invalid SonicPesa API URL' });
      return z.NEVER;
    }
  }),
  SONICPESA_API_KEY: z.string().trim().min(1),
  SONICPESA_API_SECRET: z.string().trim().min(1),
});

export type SonicPesaConfig = z.infer<typeof schema>;
export function parseSonicPesaConfig(input: Record<string, unknown>): SonicPesaConfig {
  const result = schema.safeParse(input);
  if (!result.success) {
    const fields = [...new Set(result.error.issues.map(issue => issue.path.join('.')))];
    throw new Error(`Invalid or missing SonicPesa configuration: ${fields.join(', ')}`);
  }
  return result.data;
}
