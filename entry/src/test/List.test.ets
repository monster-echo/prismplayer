import localUnitTest from './LocalUnit.test';
import playerControlsTest from './PlayerControls.test';

export default function testsuite() {
  localUnitTest();
  playerControlsTest();
}
