export type PaymentRequest={id:string;residentId:string;name?:string;phone:string;amount:number;currency:'TZS';idempotencyKey:string};
export type VerifiedPayment={eventId:string;paymentId:string;providerReference:string;amount:number;currency:'TZS'};
export type PaymentReconciliation=
 | {status:'pending'}
 | {status:'failed';reason:'insufficient_funds'|'rejected'}
 | {status:'successful';payment:VerifiedPayment};
export type PaymentInitiationErrorCode='method_unavailable'|'invalid_phone';
export class PaymentInitiationError extends Error {
 constructor(readonly code:PaymentInitiationErrorCode){super(code);this.name='PaymentInitiationError';}
}
export interface PaymentProvider {
 readonly name:string;
 initiate(request:PaymentRequest):Promise<{reference:string|null;checkoutUrl?:string;status:'pending'}>;
 verifyWebhook(rawBody:string,headers:Headers):Promise<VerifiedPayment|null>;
 reconcile?(paymentId:string):Promise<PaymentReconciliation>;
}
