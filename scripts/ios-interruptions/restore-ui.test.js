// Run with Jest and the React version's matching react-test-renderer.
// The built wrapper is also the package's CommonJS entry point.
const React = require('react');
const {act, create} = require('react-test-renderer');
const mockPropCommit = jest.fn();
beforeAll(() => { global.IS_REACT_ACT_ENVIRONMENT = true; });
afterAll(() => { delete global.IS_REACT_ACT_ENVIRONMENT; });

jest.mock('react-native', () => ({
  View: 'View',
  StyleSheet: {},
  Platform: {OS: 'ios'},
  processColor: () => null,
}));
jest.mock('../../lib/utils', () => ({getReactTag: () => 42}));
jest.mock('../../lib/specs/NativeVideoManager', () => ({}));
jest.mock('../../lib/specs/VideoNativeComponent', () => {
  const React = require('react');
  return React.forwardRef((props, ref) => {
    const answer = props.restoreUserInterfaceForPIPStopCompletionHandler;
    React.useImperativeHandle(ref, () => ({}));
    React.useLayoutEffect(() => { mockPropCommit(answer); }, [answer]);
    return null;
  });
});

const Video = require('../../lib/Video').default;
const manager = require('../../lib/specs/NativeVideoManager');

async function mountVideo() {
  const ref = React.createRef();
  let player;
  await act(async () => { player = create(React.createElement(Video, {ref})); });
  mockPropCommit.mockClear();
  return {ref, player};
}

it('delivers equal PiP answers separately through the native command', async () => {
  const command = jest.fn();
  manager.restorePictureInPictureUICmd = command;
  const {ref, player} = await mountVideo();

  await act(async () => {
    for (const restored of [true, true, false, false]) {
      ref.current.restoreUserInterfaceForPictureInPictureStopCompleted(restored);
    }
  });

  expect(command.mock.calls).toEqual([[42, true], [42, true], [42, false], [42, false]]);
  expect(mockPropCommit).not.toHaveBeenCalled();
  await act(async () => player.unmount());
});

it('leaves the next legacy PiP request pending until JS acknowledges it', async () => {
  manager.restorePictureInPictureUICmd = undefined;
  const {ref, player} = await mountVideo();
  const first = jest.fn();
  const second = jest.fn();
  const requests = [first, second];
  // The legacy BOOL setter receives false when Fabric clears the prop. Model
  // the second native request arriving before any follow-up JS prop commit.
  mockPropCommit.mockImplementation(answer => requests.shift()?.(answer ?? false));

  try {
    await act(async () => ref.current.restoreUserInterfaceForPictureInPictureStopCompleted(true));
    expect(first.mock.calls).toEqual([[true]]);
    expect(second).not.toHaveBeenCalled();
    await act(async () => ref.current.restoreUserInterfaceForPictureInPictureStopCompleted(false));
    expect(second.mock.calls).toEqual([[false]]);
    expect(mockPropCommit.mock.calls).toEqual([[true], [false]]);
  } finally {
    mockPropCommit.mockReset();
    await act(async () => player.unmount());
  }
});
