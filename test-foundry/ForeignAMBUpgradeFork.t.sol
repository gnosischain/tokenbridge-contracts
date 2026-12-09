// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

// Mainnet fork test for Phase 4 of the Glamsterdam upgrade (fix 1b), plus the Phase 1 AMB cap.
// It upgrades the live Foreign AMB proxy to this repo's ForeignAMB through the owner Safe and checks that:
// - the upgrade keeps the bridge's configuration and replay protection;
// - every claim route now gives the executor at least the signed header gas;
// - a receiver callback that fits in the header gas can no longer be starved while the message is marked delivered.
//
// Run: RPC_MAINNET=<url> forge test --match-path test-foundry/ForeignAMBUpgradeFork.t.sol
// Optional: FORK_BLOCK_MAINNET=<block> to pin the fork (needs an archive node for old blocks).

interface IUpgradeabilityProxy {
    function implementation() external view returns (address);
    function version() external view returns (uint256);
    function upgradeabilityOwner() external view returns (address);
    function upgradeTo(uint256 version, address implementation) external;
}

interface IForeignAMB {
    function owner() external view returns (address);
    function validatorContract() external view returns (address);
    function maxGasPerTx() external view returns (uint256);
    function setMaxGasPerTx(uint256 _maxGasPerTx) external;
    function gasPrice() external view returns (uint256);
    function sourceChainId() external view returns (uint256);
    function destinationChainId() external view returns (uint256);
    function requiredBlockConfirmations() external view returns (uint256);
    function getBridgeInterfacesVersion() external pure returns (uint64, uint64, uint64);
    function relayedMessages(bytes32 _messageId) external view returns (bool);
    function messageCallStatus(bytes32 _messageId) external view returns (bool);
    function executeSignatures(bytes calldata _data, bytes calldata _signatures) external;
    function safeExecuteSignaturesWithGasLimit(bytes calldata _data, bytes calldata _signatures, uint32 _gas) external;
    function safeExecuteSignaturesWithAutoGasLimit(bytes calldata _data, bytes calldata _signatures) external;
}

interface IBridgeValidators {
    function addValidator(address _validator) external;
    function setRequiredSignatures(uint256 _requiredSignatures) external;
}

/// Callback receiver that needs RECEIVER_GAS to succeed, like the L1Unwrapper's ETH payout.
contract GasHungryReceiver {
    uint256 public constant RECEIVER_GAS = 900_000;
    mapping(uint256 => bool) public delivered;

    function onTokens(uint256 id) external {
        require(gasleft() >= RECEIVER_GAS, "receiver out of gas");
        delivered[id] = true;
    }
}

/// Models the live mediator: a failed receiver callback is ignored and the mediator call still succeeds,
/// so the AMB records the message as delivered.
contract IgnoringMediator {
    event ReceiverCallbackFailed(uint256 id);

    function handle(GasHungryReceiver receiver, uint256 id) external {
        (bool ok, ) = address(receiver).call(abi.encodeCall(GasHungryReceiver.onTokens, (id)));
        if (!ok) emit ReceiverCallbackFailed(id);
    }
}

contract ForeignAMBUpgradeForkTest is Test {
    address constant FOREIGN_AMB = 0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e;
    address constant ETHEREUM_SAFE = 0x42F38ec5A75acCEc50054671233dfAC9C0E7A3F6;

    // A message relayed on mainnet before the upgrade (block 26592265). It must stay relayed.
    bytes32 constant OLD_RELAYED_MESSAGE = 0x00050000a7823d6f1e31569f51861e345b30c6bebf70ebe7000000000001faff;

    uint256 constant HOME_CHAIN_ID = 100;
    uint256 constant FOREIGN_CHAIN_ID = 1;
    // header gas for handleNativeTokensAndCall (WETH-to-ETH unwraps).
    uint32 constant HEADER_GAS = 1_000_000;
    uint256 constant NEW_MAX_GAS_PER_TX = 5_000_000;

    IForeignAMB amb = IForeignAMB(FOREIGN_AMB);
    IUpgradeabilityProxy proxy = IUpgradeabilityProxy(FOREIGN_AMB);

    GasHungryReceiver receiver;
    IgnoringMediator mediator;
    uint256 validatorPk = 0xA11CE;
    uint256 nonce;

    // Configuration read before the upgrade.
    address oldImplementation;
    uint256 oldVersion;
    address oldOwner;
    address oldValidatorContract;
    uint256 oldGasPrice;
    uint256 oldSourceChainId;
    uint256 oldDestinationChainId;
    uint256 oldRequiredBlockConfirmations;

    function setUp() public {
        uint256 forkBlock = vm.envOr("FORK_BLOCK_MAINNET", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(vm.envString("RPC_MAINNET"));
        else vm.createSelectFork(vm.envString("RPC_MAINNET"), forkBlock);

        oldImplementation = proxy.implementation();
        oldVersion = proxy.version();
        oldOwner = amb.owner();
        oldValidatorContract = amb.validatorContract();
        oldGasPrice = amb.gasPrice();
        oldSourceChainId = amb.sourceChainId();
        oldDestinationChainId = amb.destinationChainId();
        oldRequiredBlockConfirmations = amb.requiredBlockConfirmations();

        assertEq(proxy.upgradeabilityOwner(), ETHEREUM_SAFE, "proxy owner is not the Ethereum Safe");
        assertEq(oldOwner, ETHEREUM_SAFE, "AMB owner is not the Ethereum Safe");

        // Test-only: let one known key sign messages (the live bridge needs 4 of 7 validators).
        vm.startPrank(ETHEREUM_SAFE);
        IBridgeValidators(oldValidatorContract).addValidator(vm.addr(validatorPk));
        IBridgeValidators(oldValidatorContract).setRequiredSignatures(1);
        vm.stopPrank();

        receiver = new GasHungryReceiver();
        mediator = new IgnoringMediator();
    }

    // ---- upgrade ----

    /// Phase 1 step 5 and Phase 4 steps 13-14, as the Safe would run them.
    function _upgrade() internal returns (address newImplementation) {
        newImplementation = deployCode("ForeignAMB.sol:ForeignAMB");
        vm.startPrank(ETHEREUM_SAFE);
        amb.setMaxGasPerTx(NEW_MAX_GAS_PER_TX);
        proxy.upgradeTo(oldVersion + 1, newImplementation);
        vm.stopPrank();
    }

    function test_upgrade_keepsConfigurationAndReplayProtection() public {
        assertTrue(amb.relayedMessages(OLD_RELAYED_MESSAGE), "fork predates the reference message");

        address newImplementation = _upgrade();

        assertEq(proxy.implementation(), newImplementation);
        assertTrue(newImplementation != oldImplementation);
        assertEq(proxy.version(), oldVersion + 1);
        assertEq(proxy.upgradeabilityOwner(), ETHEREUM_SAFE);

        assertEq(amb.owner(), oldOwner);
        assertEq(amb.validatorContract(), oldValidatorContract);
        assertEq(amb.gasPrice(), oldGasPrice);
        assertEq(amb.sourceChainId(), oldSourceChainId);
        assertEq(amb.destinationChainId(), oldDestinationChainId);
        assertEq(amb.requiredBlockConfirmations(), oldRequiredBlockConfirmations);
        assertEq(amb.maxGasPerTx(), NEW_MAX_GAS_PER_TX);
        (uint64 major, , ) = amb.getBridgeInterfacesVersion();
        assertEq(major, 6);

        assertTrue(amb.relayedMessages(OLD_RELAYED_MESSAGE));
    }

    function test_upgrade_onlyByProxyOwner() public {
        address newImplementation = deployCode("ForeignAMB.sol:ForeignAMB");
        vm.expectRevert();
        proxy.upgradeTo(oldVersion + 1, newImplementation);
        assertEq(proxy.implementation(), oldImplementation);
    }

    // ---- before the upgrade: the bug this upgrade fixes ----

    function test_beforeUpgrade_gasLimitBelowHeader_strandsReceiver() public {
        (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs) = _message(HEADER_GAS);

        amb.safeExecuteSignaturesWithGasLimit(message, sigs, 800_000);

        assertTrue(amb.relayedMessages(msgId));
        assertTrue(amb.messageCallStatus(msgId));
        assertFalse(receiver.delivered(id), "expected the live AMB to strand the receiver");
    }

    function test_beforeUpgrade_autoGas_strandsReceiver() public {
        (uint256 strandedAt, ) = _sweepAutoGas(HEADER_GAS, 150_000, 2_000_000, 5_000);
        assertGt(strandedAt, 0, "expected the live AMB to strand the receiver under auto gas");
        emit log_named_uint("live AMB: auto gas strands the receiver at tx gas", strandedAt);
    }

    // ---- after the upgrade ----

    function test_afterUpgrade_gasLimitBelowHeader_reverts() public {
        _upgrade();
        (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs) = _message(HEADER_GAS);

        vm.expectRevert();
        amb.safeExecuteSignaturesWithGasLimit(message, sigs, 800_000);
        vm.expectRevert();
        amb.safeExecuteSignaturesWithGasLimit(message, sigs, HEADER_GAS - 1);

        assertFalse(amb.relayedMessages(msgId));
        assertFalse(receiver.delivered(id));

        // The reverted claim stays claimable: retry with the header gas.
        amb.safeExecuteSignaturesWithGasLimit(message, sigs, HEADER_GAS);
        assertTrue(amb.messageCallStatus(msgId));
        assertTrue(receiver.delivered(id));
    }

    function test_afterUpgrade_gasLimitAboveHeader_delivers() public {
        _upgrade();
        (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs) = _message(HEADER_GAS);

        amb.safeExecuteSignaturesWithGasLimit(message, sigs, 2 * HEADER_GAS);

        assertTrue(amb.messageCallStatus(msgId));
        assertTrue(receiver.delivered(id));
    }

    function test_afterUpgrade_executeSignatures_delivers() public {
        _upgrade();
        (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs) = _message(HEADER_GAS);

        amb.executeSignatures(message, sigs);

        assertTrue(amb.messageCallStatus(msgId));
        assertTrue(receiver.delivered(id));
    }

    /// Sweeps tx gas over the whole range where the live AMB strands the receiver.
    function test_afterUpgrade_autoGas_neverStrandsReceiver() public {
        _upgrade();
        (uint256 strandedAt, uint256 firstSuccess) = _sweepAutoGas(HEADER_GAS, 150_000, 2_000_000, 5_000);

        assertEq(strandedAt, 0, "receiver stranded under auto gas after the upgrade");
        assertGt(firstSuccess, 0, "no auto-gas claim succeeded up to 2M tx gas");
        emit log_named_uint("upgraded AMB: lowest auto-gas tx gas that succeeds (5k steps)", firstSuccess);
    }

    /// Any route, any gas: a claim either reverts (and stays claimable) or reaches the receiver.
    /// forge-config: default.fuzz.runs = 256
    function testFuzz_afterUpgrade_claimNeverStrandsReceiver(uint256 txGas, uint32 gasArg, uint8 route) public {
        _upgrade();
        txGas = bound(txGas, 200_000, 4_000_000);
        route = route % 3;
        (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs) = _message(HEADER_GAS);

        bool ok;
        if (route == 0) {
            (ok, ) = address(amb).call{gas: txGas}(abi.encodeCall(IForeignAMB.executeSignatures, (message, sigs)));
        } else if (route == 1) {
            (ok, ) = address(amb).call{gas: txGas}(
                abi.encodeCall(IForeignAMB.safeExecuteSignaturesWithGasLimit, (message, sigs, gasArg))
            );
        } else {
            (ok, ) = address(amb).call{gas: txGas}(
                abi.encodeCall(IForeignAMB.safeExecuteSignaturesWithAutoGasLimit, (message, sigs))
            );
        }

        if (!ok) {
            assertFalse(amb.relayedMessages(msgId), "reverted claim left the message relayed");
        } else if (amb.messageCallStatus(msgId)) {
            assertTrue(receiver.delivered(id), "message marked delivered but the receiver was starved");
        } else {
            // Only executeSignatures records a failed call; that message can be refunded, nothing is stranded.
            assertEq(route, 0);
            assertFalse(receiver.delivered(id));
        }
    }

    // ---- helpers ----

    /// Tries auto-gas claims from `from` to `to` tx gas until one succeeds.
    /// Returns the tx gas of a claim that succeeded without reaching the receiver (0 if none),
    /// and of the first claim that succeeded (0 if none).
    function _sweepAutoGas(uint32 headerGas, uint256 from, uint256 to, uint256 step)
        internal
        returns (uint256 strandedAt, uint256 firstSuccess)
    {
        for (uint256 g = from; g <= to; g += step) {
            (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs) = _message(headerGas);
            try amb.safeExecuteSignaturesWithAutoGasLimit{gas: g}(message, sigs) {
                assertTrue(amb.messageCallStatus(msgId));
                if (firstSuccess == 0) firstSuccess = g;
                if (!receiver.delivered(id)) return (g, firstSuccess);
            } catch {
                assertFalse(amb.relayedMessages(msgId));
            }
        }
    }

    /// A Gnosis -> Ethereum message to the mock mediator, signed by the test validator.
    function _message(uint32 headerGas)
        internal
        returns (bytes32 msgId, uint256 id, bytes memory message, bytes memory sigs)
    {
        id = ++nonce;
        // Version prefix 0x00050000; the high nonce bits keep test ids apart from real ones.
        msgId = bytes32(uint256(0x00050000) << 224) | bytes32(uint256(0xC1A1) << 64) | bytes32(id);
        message = abi.encodePacked(
            msgId,
            address(0xBEEF), // sender on Gnosis
            address(mediator), // executor
            headerGas,
            uint8(1), // source chain id length
            uint8(1), // destination chain id length
            uint8(0), // data type
            uint8(HOME_CHAIN_ID),
            uint8(FOREIGN_CHAIN_ID),
            abi.encodeCall(IgnoringMediator.handle, (receiver, id))
        );
        bytes32 hash = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n", vm.toString(message.length), message));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(validatorPk, hash);
        sigs = abi.encodePacked(uint8(1), v, r, s);
    }
}
