import e2eT1P1Tests from './E2E_T1_P1.test';
import e2eT1P2P3Tests from './E2E_T1_P2P3.test';
import e2eT2BoundariesTests from './E2E_T2_Boundaries.test';
import e2eT3CombinationsTests from './E2E_T3_Combinations.test';
import e2eT4ScenariosTests from './E2E_T4_Scenarios.test';

export default function e2eTestSuite(): void {
  e2eT1P1Tests();
  e2eT1P2P3Tests();
  e2eT2BoundariesTests();
  e2eT3CombinationsTests();
  e2eT4ScenariosTests();
}
