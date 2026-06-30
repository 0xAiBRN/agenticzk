// chain.ts — BARREL (Bulgu #13, 2026-05-22).
//
// This file used to be a ~600-line god-module carrying five responsibilities.
// It was split into three single-responsibility modules; chain.ts now only
// re-exports them so the 19 call sites that `import { ... } from "./chain.js"`
// keep working unchanged. Every export name + signature is preserved — only
// the physical location moved.
//
//   arc-chain-config.ts → chain definition (ARC_TESTNET), RPC URL config,
//                         transport factories (makeArcTransport / makeReadTransport).
//   arc-wallet.ts       → agent wallet / account / env loading (loadAgentEnv).
//   arc-tx.ts           → tx broadcast (sendUnsignedTx), client factory
//                         (makeClients), read-retry proxy + gas estimation.
//
// Dependency direction is strictly one-way: tx → wallet → config. Inter-module
// imports go straight to the source module, never through this barrel, so no
// import cycle is introduced.
export * from "./arc-chain-config.js";
export * from "./arc-wallet.js";
export * from "./arc-tx.js";
