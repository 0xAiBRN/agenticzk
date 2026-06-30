// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title IERC20 — minimal ERC-20 interface (paylaşılan).
/// @notice agenticzk'da çoklu kontratlar (TournamentOrchestrator vb.)
///         inline `interface IERC20 {...}` declare
///         ediyordu; Solidity tip sistemi farklı dosyalardaki aynı-isimli
///         interface'leri otomatik uyumlu saymadığı için test'lerde
///         implicit conversion error doğuyordu. Bu paylaşılan dosya
///         tek bir IERC20 tanımı sağlar — tüm tüketiciler buradan import.
interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
}
