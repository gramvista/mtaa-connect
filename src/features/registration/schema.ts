import { residentBaseSchema,validateOccupationSelection } from '../residents/schema';
import { z } from 'zod';

// Explicit allowlist: a visitor cannot submit an ID, approval or payment status.
export const registrationSchema = residentBaseSchema.omit({id:true,approved:true}).extend({
 months:z.union([z.literal(1),z.literal(2),z.literal(3),z.literal(6),z.literal(12)]).default(1),
 website:z.string().max(0).default(''),
}).strict().superRefine(validateOccupationSelection);
export type RegistrationInput = z.input<typeof registrationSchema>;
