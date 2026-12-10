// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

// - safeExecuteSignaturesWithGasLimit requires _gas >= the signed header gas limit;
// - safeExecuteSignaturesWithAutoGasLimit requires 63/64 of gasleft() above the header gas limit before the call.

interface IForeignAMB {
    function initialize(
        uint256 _sourceChainId,
        uint256 _destinationChainId,
        address _validatorContract,
        uint256 _maxGasPerTx,
        uint256 _gasPrice,
        uint256 _requiredBlockConfirmations,
        address _owner
    ) external returns (bool);
    function executeSignatures(bytes calldata _data, bytes calldata _signatures) external;
    function safeExecuteSignatures(bytes calldata _data, bytes calldata _signatures) external;
    function safeExecuteSignaturesWithGasLimit(bytes calldata _data, bytes calldata _signatures, uint32 _gas) external;
    function safeExecuteSignaturesWithAutoGasLimit(bytes calldata _data, bytes calldata _signatures) external;
    function relayedMessages(bytes32 _messageId) external view returns (bool);
    function messageCallStatus(bytes32 _messageId) external view returns (bool);
}

interface IBridgeValidators {
    function initialize(uint256 _requiredSignatures, address[] calldata _initialValidators, address _owner)
        external
        returns (bool);
}

/// Records the gas it received. Needs only ~25k gas to succeed.
contract GasProbe {
    uint256 public lastGas;

    function ping() external {
        lastGas = gasleft();
    }
}

contract ForeignAMBHeaderGasTest is Test {
    uint256 constant FOREIGN_CHAIN_ID = 1;
    uint256 constant HOME_CHAIN_ID = 100;
    uint32 constant HEADER_GAS = 1_000_000;

    IForeignAMB amb;
    GasProbe probe;
    uint256 validatorPk = 0xA11CE;
    address validator;
    uint64 nonce;

    function setUp() public {
        validator = vm.addr(validatorPk);

        address validators = deployCode("BridgeValidators.sol:BridgeValidators");
        address[] memory list = new address[](1);
        list[0] = validator;
        IBridgeValidators(validators).initialize(1, list, address(this));

        amb = IForeignAMB(deployCode("ForeignAMB.sol:ForeignAMB"));
        amb.initialize(FOREIGN_CHAIN_ID, HOME_CHAIN_ID, validators, 5_000_000, 1 gwei, 1, address(this));

        probe = new GasProbe();
    }

    // ---- helpers ----

    function _message(uint32 headerGas) internal returns (bytes32 msgId, bytes memory message) {
        msgId = bytes32(uint256(0x00050000) << 224) | bytes32(uint256(++nonce));
        message = abi.encodePacked(
            msgId,
            address(0xBEEF), // sender on Gnosis
            address(probe), // executor
            headerGas,
            uint8(1), // source chain id length
            uint8(1), // destination chain id length
            uint8(0), // data type
            uint8(HOME_CHAIN_ID),
            uint8(FOREIGN_CHAIN_ID),
            abi.encodeCall(GasProbe.ping, ())
        );
    }

    function _sign(bytes memory message) internal view returns (bytes memory) {
        bytes32 hash = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n", vm.toString(message.length), message)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(validatorPk, hash);
        return abi.encodePacked(uint8(1), v, r, s);
    }

    // ---- safeExecuteSignaturesWithGasLimit ----

    function test_gasLimit_belowHeader_reverts() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        bytes memory sigs = _sign(message);

        // The callee needs far less than this, but the relayer may not cut below the header.
        vm.expectRevert();
        amb.safeExecuteSignaturesWithGasLimit(message, sigs, HEADER_GAS - 1);

        vm.expectRevert();
        amb.safeExecuteSignaturesWithGasLimit(message, sigs, 100_000);

        assertFalse(amb.relayedMessages(msgId));
    }

    function test_gasLimit_atHeader_succeeds() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        amb.safeExecuteSignaturesWithGasLimit(message, _sign(message), HEADER_GAS);

        assertTrue(amb.relayedMessages(msgId));
        assertTrue(amb.messageCallStatus(msgId));
        assertGt(probe.lastGas(), HEADER_GAS - 5_000);
    }

    function test_gasLimit_aboveHeader_succeeds() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        amb.safeExecuteSignaturesWithGasLimit(message, _sign(message), 2 * HEADER_GAS);

        assertTrue(amb.messageCallStatus(msgId));
        assertGt(probe.lastGas(), 2 * HEADER_GAS - 5_000);
    }

    function test_gasLimit_atHeader_notEnoughTxGas_reverts() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        bytes memory sigs = _sign(message);

        vm.expectRevert();
        amb.safeExecuteSignaturesWithGasLimit{gas: 900_000}(message, sigs, HEADER_GAS);
        assertFalse(amb.relayedMessages(msgId));
    }

    // ---- safeExecuteSignaturesWithAutoGasLimit ----

    function test_autoGas_belowHeader_reverts() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        bytes memory sigs = _sign(message);

        // Before the fix this succeeded: the callee only needs ~25k.
        vm.expectRevert();
        amb.safeExecuteSignaturesWithAutoGasLimit{gas: 500_000}(message, sigs);

        vm.expectRevert();
        amb.safeExecuteSignaturesWithAutoGasLimit{gas: 1_000_000}(message, sigs);

        assertFalse(amb.relayedMessages(msgId));
    }

    function test_autoGas_aboveHeader_succeeds() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        amb.safeExecuteSignaturesWithAutoGasLimit{gas: 3_000_000}(message, _sign(message));

        assertTrue(amb.messageCallStatus(msgId));
        assertGt(probe.lastGas(), HEADER_GAS);
    }

    /// Whenever the auto-gas relay goes through, the callee got at least (about) the header gas.
    function testFuzz_autoGas_neverStarvesCallee(uint256 txGas) public {
        txGas = bound(txGas, 200_000, 3_000_000);
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        bytes memory sigs = _sign(message);

        try amb.safeExecuteSignaturesWithAutoGasLimit{gas: txGas}(message, sigs) {
            assertTrue(amb.messageCallStatus(msgId));
            // CALL's own access cost is paid after the gasleft() check, so allow a small slack.
            assertGt(probe.lastGas(), HEADER_GAS - 5_000);
        } catch {
            assertFalse(amb.relayedMessages(msgId));
        }
    }

    // ---- executeSignatures (header gas) is unchanged ----

    function test_executeSignatures_usesHeaderGas() public {
        (bytes32 msgId, bytes memory message) = _message(HEADER_GAS);
        amb.executeSignatures(message, _sign(message));

        assertTrue(amb.messageCallStatus(msgId));
        assertGt(probe.lastGas(), HEADER_GAS - 5_000);
        assertLt(probe.lastGas(), HEADER_GAS);
    }
}
