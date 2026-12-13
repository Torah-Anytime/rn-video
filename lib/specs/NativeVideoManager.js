"use strict";
Object.defineProperty(exports, "__esModule", { value: true });
exports.supportsPlaybackIntent = void 0;
const react_native_1 = require("react-native");
function supportsPlaybackIntent() {
    if (react_native_1.Platform.OS !== 'ios' ||
        typeof react_native_1.NativeModules.VideoManager?.setPlaybackIntentCmd !== 'function') {
        return false;
    }
    const config = react_native_1.UIManager.getViewManagerConfig?.('RCTVideo');
    return !!config?.NativeProps?.playbackIntent;
}
exports.supportsPlaybackIntent = supportsPlaybackIntent;
exports.default = react_native_1.NativeModules.VideoManager;
//# sourceMappingURL=NativeVideoManager.js.map