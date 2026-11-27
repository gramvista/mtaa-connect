export const paymentPlans = [
  { months: 1, amount: 500 }, { months: 2, amount: 1000 }, { months: 3, amount: 1500 },
  { months: 6, amount: 3000 }, { months: 12, amount: 6000 },
] as const;
export type PaymentPlanMonths = typeof paymentPlans[number]['months'];
export function planForMonths(months: number) {
  return paymentPlans.find(plan => plan.months === months);
}
