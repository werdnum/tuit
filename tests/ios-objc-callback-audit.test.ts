import { describe, expect, it } from "vitest";
import { findBridgedMainActorCallbacks } from "./harness/ios-objc-callback-audit.ts";

describe("ios-objc-callback-audit", () => {
  it("flags a @MainActor closure bridged directly to an ObjC stack block", () => {
    const disasm = `
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZ:
    100: adrp x8, __NSConcreteStackBlock@GOTPAGE
    104: adrp x8, _$sSo6BGTaskCIegg_ABIeyBy_TR@PAGE
    108: adrp x8, _$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCcfU_@PAGE
    10c: ret
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCcfU_:
    200: bl _swift_task_isCurrentExecutor
    204: ret
`;
    expect(findBridgedMainActorCallbacks(disasm)).toEqual([
      {
        caller: "_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZ",
        callback: "_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCcfU_",
      },
    ]);
  });

  it("flags a @MainActor closure bridged via an imported ObjC wrapper and partial apply forwarder", () => {
    const disasm = `
_$s4Tuit7SessionC11startSignInyyYaFTY1_:
    100: adrp x2, _$s4Tuit7SessionC11startSignInyyYaFy10Foundation3URLVSg_s5Error_pSgtcfU_TA@PAGE
    104: bl _$sSo26ASWebAuthenticationSessionC3url8callback17completionHandlerABcfC
    108: ret
_$sSo26ASWebAuthenticationSessionC3url8callback17completionHandlerABcfC:
    150: bl _$sSo26ASWebAuthenticationSessionC3url8callback17completionHandlerABcfcTO
    154: ret
_$sSo26ASWebAuthenticationSessionC3url8callback17completionHandlerABcfcTO:
    200: adrp x8, __NSConcreteStackBlock@GOTPAGE
    204: adrp x8, _$s10Foundation3URLVSgs5Error_pSgIegng_So5NSURLCSgSo7NSErrorCSgIeyByy_TR@PAGE
    208: ret
_$s4Tuit7SessionC11startSignInyyYaFy10Foundation3URLVSg_s5Error_pSgtcfU_TA:
    300: bl _$s4Tuit7SessionC11startSignInyyYaFy10Foundation3URLVSg_s5Error_pSgtcfU_
    304: ret
_$s4Tuit7SessionC11startSignInyyYaFy10Foundation3URLVSg_s5Error_pSgtcfU_:
    400: bl _swift_task_isCurrentExecutor
    404: ret
`;
    expect(findBridgedMainActorCallbacks(disasm)).toEqual([
      {
        caller: "_$s4Tuit7SessionC11startSignInyyYaFTY1_",
        callback: "_$s4Tuit7SessionC11startSignInyyYaFy10Foundation3URLVSg_s5Error_pSgtcfU_",
      },
    ]);
  });

  it("flags an explicitly @MainActor @Sendable closure with an executor check", () => {
    const disasm = `
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZ:
    100: adrp x8, __NSConcreteStackBlock@GOTPAGE
    104: adrp x8, _$sSo6BGTaskCIegg_ABIeyBy_TR@PAGE
    108: adrp x8, _$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCYbcfU_@PAGE
    10c: ret
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCYbcfU_:
    200: bl _swift_task_isCurrentExecutor
    204: ret
`;
    expect(findBridgedMainActorCallbacks(disasm)).toEqual([
      {
        caller: "_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZ",
        callback: "_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCYbcfU_",
      },
    ]);
  });

  it("allows @Sendable, non-escaping, and nonisolated closures", () => {
    const disasm = `
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZ:
    100: adrp x8, __NSConcreteStackBlock@GOTPAGE
    104: adrp x8, _$sSo6BGTaskCIegg_ABIeyBy_TR@PAGE
    108: adrp x8, _$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCYbcfU_@PAGE
    10c: adrp x8, _$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySSXEfU_@PAGE
    110: adrp x8, _$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZyyYacfU_@PAGE
    114: ret
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySo6BGTaskCYbcfU_:
    200: ret
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZySSXEfU_:
    210: bl _swift_task_isCurrentExecutor
    214: ret
_$s4Tuit9WatchSyncC25registerBackgroundRefreshyyFZyyYacfU_:
    220: bl _swift_task_isCurrentExecutor
    224: ret
`;
    expect(findBridgedMainActorCallbacks(disasm)).toEqual([]);
  });
});
