'use client';
import { useState } from 'react';
import { createPayment } from '@/features/payments/actions';
import { ActionForm } from '@/components/ui/form';
import { adminText as t } from '@/i18n/admin';
export function PaymentForm({residentId,idempotencyKey}:{residentId:string;idempotencyKey:string}){
 const [key]=useState(idempotencyKey);
 return <ActionForm action={createPayment} label={t.createPayment}><input type="hidden" name="resident_id" value={residentId}/><input type="hidden" name="key" value={key}/><label className="block text-sm">{t.subscriptionTerm}<select className="mt-1 block min-h-11 w-full rounded-lg border bg-background px-3" name="months" defaultValue="6">{[[1,500],[2,1000],[3,1500],[6,3000],[12,6000]].map(([months,amount])=><option key={months} value={months}>{months} {t.months} — TSh {amount.toLocaleString()}</option>)}</select></label><p className="text-sm text-muted-foreground">{t.paymentPending}</p></ActionForm>;
}
