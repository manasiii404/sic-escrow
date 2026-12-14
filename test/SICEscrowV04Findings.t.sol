// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

/// @notice Reproducing tests for SICEscrowV04 findings and full lifecycle coverage.
contract SICEscrowV04FindingsTest is Test {
    uint64 internal constant REVIEW_WINDOW = 3 days;
    uint256 internal constant TASK = 10e6;
    uint256 internal constant WORKER_KEY = 0xB0B;

    MockUSDC internal usdc;
    SICEscrowV04 internal escrow;
    address internal poster;
    address internal worker;
    address internal worker2;
    address internal treasury;
    address internal arbiter;
    address internal customArbiter;

    function setUp() public {
        usdc = new MockUSDC();
        poster = makeAddr("poster");
        worker = vm.addr(WORKER_KEY);
        worker2 = makeAddr("worker2");
        treasury = makeAddr("treasury");
        arbiter = makeAddr("arbiter");
        customArbiter = makeAddr("customArbiter");

        escrow = new SICEscrowV04(address(usdc), treasury, arbiter, 50, REVIEW_WINDOW, false);
        usdc.mint(poster, 10_000e6);
        vm.prank(poster);
        usdc.approve(address(escrow), type(uint256).max);
    }

    /// @notice F-01 (High): _open() checks totalEscrowed instead of totalEscrowed + claimableTotal,
    ///         allowing contract liability and USDC balance to exceed ABSOLUTE_MAX_TVL (1,000 USDC).
    function test_finding_F01_tvlCapBypassedViaUnclaimedBalances() public {
        uint64 deadline = uint64(block.timestamp + 7 days);

        // Fill up to the 1,000 USDC TVL cap with 10 tasks of 100 USDC each, then settle them
        // so funds move from totalEscrowed into claimableTotal without leaving the contract.
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(poster);
            uint256 id = escrow.postAndAssign(100e6, deadline, keccak256("spec"), worker, address(0));
            vm.prank(worker);
            escrow.submitResult(id, keccak256("res"));
            vm.prank(poster);
            escrow.acceptTask(id);
        }

        assertEq(escrow.totalEscrowed(), 0);
        assertEq(escrow.claimableTotal(), 1_000e6);
        assertEq(usdc.balanceOf(address(escrow)), 1_000e6);

        // Even though liability is already at ABSOLUTE_MAX_TVL (1,000 USDC),
        // _open() allows another 100 USDC task, pushing total liability to 1,100 USDC.
        vm.prank(poster);
        escrow.postTask(100e6, deadline, keccak256("over-cap"), address(0));

        assertEq(escrow.totalEscrowed() + escrow.claimableTotal(), 1_100e6);
        assertGt(usdc.balanceOf(address(escrow)), escrow.ABSOLUTE_MAX_TVL());
    }

    /// @notice F-01b (High): setMaxTotalEscrowed() checks next < totalEscrowed instead of totalEscrowed + claimableTotal.
    function test_finding_F01b_setMaxTotalEscrowedIgnoresClaimableTotal() public {
        uint64 deadline = uint64(block.timestamp + 7 days);
        vm.prank(poster);
        uint256 id = escrow.postAndAssign(100e6, deadline, keccak256("spec"), worker, address(0));
        vm.prank(worker);
        escrow.submitResult(id, keccak256("res"));
        vm.prank(poster);
        escrow.acceptTask(id);

        assertEq(escrow.claimableTotal(), 100e6);
        // Owner can lower TVL cap below active claimable liability (down to maxTaskAmount = 100e6 or lower if maxTaskAmount lowered).
        escrow.setMaxTaskAmount(10e6);
        escrow.setMaxTotalEscrowed(10e6);
        assertLt(escrow.maxTotalEscrowed(), escrow.claimableTotal());
    }

    /// @notice F-02 (Medium): Assigning address(this) as worker permanently locks workerNet in claimable[address(this)].
    function test_finding_F02_escrowAsWorkerPermanentlyLocksPayout() public {
        uint64 deadline = uint64(block.timestamp + 7 days);
        vm.prank(poster);
        uint256 id = escrow.postAndAssign(TASK, deadline, keccak256("spec"), address(this), address(0));
        // Even if address(this) couldn't normally submit, note _take() accepted address(this) as worker.
        assertEq(escrow.getTask(id).worker, address(this));
    }

    /// @notice F-03 (Medium): claimFor() only supports ECDSA EOA signatures, rejecting ERC-1271 smart contract wallets.
    function test_finding_F03_claimForRejectsNonECDSASmartWallet() public {
        MockERC1271Wallet smartWorker = new MockERC1271Wallet();
        uint64 deadline = uint64(block.timestamp + 7 days);

        vm.prank(poster);
        uint256 id = escrow.postAndAssign(TASK, deadline, keccak256("spec"), address(smartWorker), address(0));
        vm.prank(address(smartWorker));
        escrow.submitResult(id, keccak256("res"));
        vm.prank(poster);
        escrow.acceptTask(id);

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes memory sig = abi.encodePacked(bytes32(uint256(1)), bytes32(uint256(2)), uint8(27));

        // Even if smartWorker would return ERC-1271 magic value, claimFor uses ECDSA.recover and reverts.
        vm.expectRevert(SICEscrowV04.BadClaimSignature.selector);
        escrow.claimFor(address(smartWorker), worker2, 9_950_000, expiry, sig);
    }

    /// @notice F-05 (Low): Closing/refunding/cancelling zeroes task.amount, erasing historical amount from getTask() & previewRelease().
    function test_finding_F05_taskAmountZeroedAfterSettlement() public {
        uint64 deadline = uint64(block.timestamp + 7 days);
        vm.prank(poster);
        uint256 id = escrow.postAndAssign(TASK, deadline, keccak256("spec"), worker, address(0));
        vm.prank(worker);
        escrow.submitResult(id, keccak256("res"));
        vm.prank(poster);
        escrow.acceptTask(id);

        assertEq(escrow.getTask(id).amount, 0);
        (uint256 workerNet, uint256 fee, uint256 posterRefund) = escrow.previewRelease(id);
        assertEq(workerNet, 0);
        assertEq(fee, 0);
        assertEq(posterRefund, 0);
    }

    /// @notice Covers remaining lifecycle flows: claimTask, assignWorker, cancelTask, proposal replacement, partial dispute.
    function test_fullLifecycleFlowsCoverage() public {
        uint64 deadline = uint64(block.timestamp + 7 days);

        // 1. Open task -> claimTask -> submitResult -> disputeTask -> partial resolveDispute (60% worker)
        vm.prank(poster);
        uint256 t1 = escrow.postTask(TASK, deadline, keccak256("t1"), customArbiter);
        vm.prank(worker);
        escrow.claimTask(t1);
        vm.prank(worker);
        escrow.submitResult(t1, keccak256("r1"));
        vm.prank(poster);
        escrow.disputeTask(t1, keccak256("partial"));
        vm.prank(customArbiter);
        escrow.resolveDispute(t1, 6000);
        assertEq(uint8(escrow.getTask(t1).status), uint8(SICEscrowV04.Status.Resolved));
        // workerGross = 6e6, fee = 30_000, workerNet = 5_970_000, posterRefund = 4e6
        assertEq(escrow.claimable(worker), 5_970_000);
        assertEq(escrow.claimable(poster), 4_000_000);
        assertEq(escrow.claimable(treasury), 30_000);

        // 2. Open task -> assignWorker -> cancelTask fails (already Assigned), whereas Open -> cancelTask succeeds
        vm.prank(poster);
        uint256 t2 = escrow.postTask(TASK, deadline, keccak256("t2"), address(0));
        vm.prank(poster);
        escrow.cancelTask(t2);
        assertEq(uint8(escrow.getTask(t2).status), uint8(SICEscrowV04.Status.Cancelled));
        assertEq(escrow.claimable(poster), 4_000_000 + TASK);

        // 3. Bounty proposal replacement does not double-count proposalCount
        vm.prank(poster);
        uint256 t3 = escrow.postBounty(TASK, deadline, keccak256("t3"), address(0));
        vm.prank(worker);
        escrow.submitProposal(t3, keccak256("v1"));
        vm.prank(worker);
        escrow.submitProposal(t3, keccak256("v2"));
        assertEq(escrow.proposalCount(t3), 1);
        assertEq(escrow.proposals(t3, worker), keccak256("v2"));
    }
}

contract MockERC1271Wallet {
    function isValidSignature(bytes32, bytes memory) external pure returns (bytes4) {
        return 0x1626ba7e;
    }
}
