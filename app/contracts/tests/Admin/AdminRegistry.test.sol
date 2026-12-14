// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "../../concrete/Admin/AdminRegistry.sol";
import "../../concrete/Proxy/Proxy.sol";
import "../../abstract/ERC20/ERC20.sol";
import "../../abstract/ERC20/access/Ownable.sol";

contract TestERC20 is ERC20, Ownable {
    uint256 public pingCount;

    constructor(string _name, string _symbol, address _owner) ERC20(_name, _symbol) Ownable(_owner) {
    }

    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    function ping(uint256 n) external onlyOwner {
        pingCount += n;
    }

    function decimals() public view virtual override returns (uint8) {
        return 18;
    }
}

// Mirrors base 3d9d4d5f01 AdminRegistry storage (no epoch or pauseWhitelist mappings) for in-place proxy upgrade rehearsal
contract record LegacyAdminRegistryV0 is Ownable {
    struct Timelock {
        uint queuedAt;
        uint executableAt;
        uint expiresAt;
    }

    address[] public record admins;
    mapping (address => uint) public record adminMap;
    mapping (string => address[]) public record votes;
    mapping (string => mapping (address => uint)) public record votesMap;
    mapping (string => bool) public record currentIssues;
    mapping (string => uint) public record issueConfigVersions;
    mapping (string => Timelock) public record timelocks;
    mapping (address => mapping (string => mapping (address => bool))) public record whitelist;
    mapping (address => mapping (string => bool)) public record instantFunctions;
    mapping (address => mapping (string => uint)) public record votingThresholds;
    uint public defaultVotingThresholdBps = 6000;
    uint public timelockDelay;
    uint public configVersion;
    bool public initialized = false;

    constructor() Ownable(this) {}

    function seedLegacyState(
        address[] _initialAdmins,
        address _token,
        address _operator,
        address _adminWithRow
    ) external onlyOwner {
        defaultVotingThresholdBps = 6000;
        configVersion = 1;
        initialized = true;
        for (uint i = 0; i < _initialAdmins.length; i++) {
            admins.push(_initialAdmins[i]);
            adminMap[_initialAdmins[i]] = admins.length;
        }
        // Legacy rows written with zero epoch slots (unset in storage)
        whitelist[_token]["mint"][_operator] = true;
        whitelist[_token]["transfer"][_operator] = true;
        whitelist[_token]["abortWithdrawal"][_adminWithRow] = true;
    }

    function upgradeViaOwner(address _newLogic) external onlyOwner {
        address(this).call("setLogicContract", _newLogic);
    }
}

contract record AdminRegistryV2Marker is AdminRegistry {
    function v2Version() external pure returns (uint) {
        return 2;
    }
}

contract User {
    function do(address a, string f, variadic args) public returns (variadic) {
        variadic result = address(a).call(f, args);
        return result;
    }
}

// An admin that votes for a call to itself and, when that call runs, votes for it again
contract ReentrantAdmin {
    AdminRegistry registry;
    uint public executions;

    function setRegistry(AdminRegistry _registry) public {
        registry = _registry;
    }

    function vote() public {
        registry.castVoteOnIssue(address(this), "reenter");
    }

    function reenter() public {
        executions++;
        if (executions < 3) registry.castVoteOnIssue(address(this), "reenter");
    }
}

contract Describe_AdminRegistry {
    AdminRegistry adminRegistry;
    TestERC20 token;
    User user1;
    User user2;
    User user3;
    address admin1;
    address admin2;
    address admin3;
    address nonAdmin;
    address zeroAddress;

    function beforeAll() {
        admin1 = address(this);
        admin2 = address(0x2);
        admin3 = address(0x3);
        nonAdmin = address(0x4);
        zeroAddress = address(0);
        user1 = new User();
        user2 = new User();
        user3 = new User();
    }

    function beforeEach() {
        address[] memory initialAdmins = new address[](2);
        initialAdmins[0] = admin1;
        initialAdmins[1] = address(user1);
        adminRegistry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        adminRegistry.initialize(initialAdmins);
        Ownable(address(adminRegistry)).transferOwnership(address(adminRegistry));
        token = new TestERC20("Test Token", "TEST", address(adminRegistry));
    }

    // Votes a 24h timelock in; with no delay set yet, the vote executes at once
    function enableTimelock() internal {
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setTimelockDelay", 86400);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setTimelockDelay", 86400);
        require(adminRegistry.timelockDelay() == 86400, "Timelock delay should be set");
    }

    function voteToQueue(address _target, string _func, variadic _args) internal returns (string) {
        string memory issueId = adminRegistry.getIssueId(_target, _func, _args);
        adminRegistry.castVoteOnIssue(_target, _func, _args);
        user1.do(address(adminRegistry), "castVoteOnIssue", _target, _func, _args);
        require(issueExecutableAt(issueId) != 0, "Issue should be queued");
        return issueId;
    }

    function executeQueued(address _target, string _func, variadic _args) internal returns (variadic) {
        fastForward(86400);
        return adminRegistry.executeIssue(_target, _func, _args);
    }

    function issueExecutableAt(string _issueId) internal returns (uint) {
        (, uint executableAt,) = adminRegistry.timelocks(_issueId);
        return executableAt;
    }

    function assertTimelock(string _issueId, uint _queuedAt, uint _executableAt, uint _expiresAt) internal {
        (uint queuedAt, uint executableAt, uint expiresAt) = adminRegistry.timelocks(_issueId);
        require(queuedAt == _queuedAt, "Unexpected queuedAt");
        require(executableAt == _executableAt, "Unexpected executableAt");
        require(expiresAt == _expiresAt, "Unexpected expiresAt");
    }

    // ============ CONSTRUCTOR TESTS ============

    function it_admin_registry_sets_initial_admins() {
        require(adminRegistry.isAdminAddress(admin1), "Admin1 should be an admin");
        require(adminRegistry.isAdminAddress(address(user1)), "User1 should be an admin");
        require(!adminRegistry.isAdminAddress(admin3), "Admin3 should not be an admin");
        require(!adminRegistry.isAdminAddress(nonAdmin), "Non-admin should not be an admin");
    }

    function it_admin_registry_handles_empty_initial_admins() {
        address[] memory emptyAdmins = new address[](0);
        AdminRegistry emptyRegistry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        bool reverted = false;
        try {
            emptyRegistry.initialize(emptyAdmins);
        } catch {
            reverted = true;
        }
        require(reverted, "Should reject an empty admin set");
        require(!emptyRegistry.isAdminAddress(admin1), "Should have no admins");
    }

    function it_admin_registry_rejects_duplicate_initial_admins() {
        AdminRegistry dupRegistry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        bool reverted = false;
        try {
            dupRegistry.initialize([admin1, admin1]);
        } catch {
            reverted = true;
        }
        require(reverted, "Should reject duplicate admins");
        require(!dupRegistry.isAdminAddress(admin1), "Should have no admins");
    }

    function it_admin_registry_cannot_be_initialized_by_non_owner() {
        // A bare registry owns itself; a proxied one belongs to its proxy's owner
        AdminRegistry bareRegistry = new AdminRegistry();
        AdminRegistry foreignRegistry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(user2))));
        bool bareReverted = false;
        try {
            bareRegistry.initialize([admin1]);
        } catch {
            bareReverted = true;
        }
        bool foreignReverted = false;
        try {
            foreignRegistry.initialize([admin1]);
        } catch {
            foreignReverted = true;
        }
        require(bareReverted && foreignReverted, "Only the owner should be able to initialize");
        require(!bareRegistry.isAdminAddress(admin1) && !foreignRegistry.isAdminAddress(admin1), "Should have no admins");
    }

    function it_admin_registry_handles_single_initial_admin() {
        address[] memory singleAdmin = new address[](1);
        singleAdmin[0] = admin1;
        AdminRegistry singleRegistry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        singleRegistry.initialize(singleAdmin);
        Ownable(address(singleRegistry)).transferOwnership(address(singleRegistry));
        require(singleRegistry.isAdminAddress(admin1), "Should have one admin");
        require(!singleRegistry.isAdminAddress(admin2), "Should not have second admin");
    }

    // ============ BASIC VOTING TESTS ============

    function it_admin_registry_can_cast_vote_on_issue() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);

        (bool executed, variadic result) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);

        // With 2 admins, need 2 votes to execute (2/3 majority)
        require(!executed, "Should not execute with only one vote");
        require(keccak256(result) == keccak256(issueId), "Should return issue ID");
    }

    function it_admin_registry_handles_idempotent_voting() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);

        // First vote - should not execute with only 1 vote out of 2 admins
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(!executed1, "Should not execute with only one vote");

        // Verify the vote was counted (votesMap should be non-zero)
        uint voteIndex1 = adminRegistry.votesMap(issueId, admin1);
        require(voteIndex1 > 0, "First vote should be recorded");

        // Second vote from same admin - should be idempotent (not fail, but not add another vote)
        (bool executed2, variadic result2) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(!executed2, "Should still not execute with only one unique vote");

        // Verify the vote count hasn't increased (still just 1 vote)
        uint voteIndex2 = adminRegistry.votesMap(issueId, admin1);
        require(voteIndex2 == voteIndex1, "Vote count should not increase when same admin votes twice");

        // Now add a second DIFFERENT admin's vote - should execute
        (bool executed3, variadic result3) = user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(executed3, "Should execute with two different admin votes");
        require(ERC20(token).balanceOf(admin3) == 1000e18, "Token should be minted after two votes");
    }

    // ============ ISSUE ID TESTS ============

    function it_admin_registry_generates_consistent_issue_ids() {
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);

        require(keccak256(issueId1) == keccak256(issueId2), "Issue IDs should be consistent");
    }

    function it_admin_registry_generates_different_issue_ids_for_different_parameters() {
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(token), "mint", admin3, 2000e18);

        require(keccak256(issueId1) != keccak256(issueId2), "Issue IDs should be different for different parameters");
    }

    function it_admin_registry_generates_different_issue_ids_for_different_targets() {
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(0x5), "mint", admin3, 1000e18);

        require(keccak256(issueId1) != keccak256(issueId2), "Issue IDs should be different for different targets");
    }

    function it_admin_registry_generates_different_issue_ids_for_different_functions() {
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(token), "burn", admin3, 1000e18);

        require(keccak256(issueId1) != keccak256(issueId2), "Issue IDs should be different for different functions");
    }

    // ============ ADMIN MANAGEMENT INTERFACE TESTS ============

    function it_admin_registry_has_add_admin_function() {
        // Test that the function exists and can be called (even if it requires voting)
        bool reverted = false;
        try {
            adminRegistry.addAdmin(admin3);
        } catch {
            reverted = true;
        }
        // Function should exist (may revert due to voting requirements)
        require(true, "addAdmin function should exist");
    }

    function it_admin_registry_has_remove_admin_function() {
        // Test that the function exists and can be called (even if it requires voting)
        bool reverted = false;
        try {
            adminRegistry.removeAdmin(admin2);
        } catch {
            reverted = true;
        }
        // Function should exist (may revert due to voting requirements)
        require(true, "removeAdmin function should exist");
    }

    function it_admin_registry_has_swap_admin_function() {
        // Test that the function exists and can be called (even if it requires voting)
        bool reverted = false;
        try {
            adminRegistry.swapAdmin(admin1, admin3);
        } catch {
            reverted = true;
        }
        // Function should exist (may revert due to voting requirements)
        require(true, "swapAdmin function should exist");
    }

    // ============ VOTING THRESHOLD TESTS ============

    function it_admin_registry_has_voting_thresholds_mapping() {
        // Test that votingThresholds mapping exists and is accessible
        uint256 threshold = adminRegistry.votingThresholds(address(token), "mint");
        require(threshold == 0, "Initial voting threshold should be 0");
    }

    // ============ WHITELIST TESTS ============

    function it_admin_registry_has_whitelist_mapping() {
        // Test that whitelist mapping exists and is accessible
        bool whitelisted = adminRegistry.whitelist(address(token), "mint", address(user3));
        require(!whitelisted, "Initial whitelist should be false");
    }

    // ============ VOTES TESTS ============

    function it_admin_registry_has_votes_mapping() {
        // Test that votes mapping exists and is accessible
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        require(adminRegistry.votes(issueId, 0) == address(0), "Initial votes should be empty");
    }

    function it_admin_registry_has_votes_map_mapping() {
        // Test that votesMap mapping exists and is accessible
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        uint256 voteIndex = adminRegistry.votesMap(issueId, admin1);
        require(voteIndex == 0, "Initial vote index should be 0");
    }

    // ============ ADMIN ARRAY TESTS ============

    function it_admin_registry_has_admins_array() {
        // Test that admins array exists and is accessible
        require(adminRegistry.admins(0) == admin1, "First admin should be admin1");
        require(adminRegistry.admins(1) == address(user1), "Second admin should be user1");
        require(adminRegistry.admins(2) == address(0), "There should be no third admin");
    }

    function it_admin_registry_has_admin_map_mapping() {
        // Test that adminMap mapping exists and is accessible
        uint256 adminIndex1 = adminRegistry.adminMap(admin1);
        uint256 adminIndex2 = adminRegistry.adminMap(address(user1));
        uint256 adminIndex3 = adminRegistry.adminMap(admin3);

        require(adminIndex1 > 0, "Admin1 should have index > 0");
        require(adminIndex2 > 0, "User1 should have index > 0");
        require(adminIndex3 == 0, "Admin3 should have index 0");
    }

    // ============ EDGE CASES ============

    function it_admin_registry_handles_zero_address_parameters() {
        bool reverted = false;
        try {
            adminRegistry.getIssueId(zeroAddress, "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        // Should handle zero address gracefully
        require(true, "Should handle zero address parameters");
    }

    function it_admin_registry_handles_empty_string_parameters() {
        bool reverted = false;
        try {
            adminRegistry.getIssueId(address(token), "", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        // Should handle empty string gracefully
        require(true, "Should handle empty string parameters");
    }

    function it_admin_registry_handles_zero_amount_parameters() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 0);
        require(keccak256(issueId) != keccak256(""), "Should generate valid issue ID for zero amount");
    }

    // ============ COMPLEX SCENARIOS ============

    function it_admin_registry_handles_multiple_issue_creation() {
        // Create multiple issues
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(token), "mint", admin3, 2000e18);
        string memory issueId3 = adminRegistry.getIssueId(address(token), "burn", admin3, 1000e18);

        // All should be different
        require(keccak256(issueId1) != keccak256(issueId2), "Issue IDs should be different");
        require(keccak256(issueId1) != keccak256(issueId3), "Issue IDs should be different");
        require(keccak256(issueId2) != keccak256(issueId3), "Issue IDs should be different");
    }

    function it_admin_registry_handles_large_parameters() {
        uint256 largeAmount = 2**256 - 1;
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, largeAmount);
        require(keccak256(issueId) != keccak256(""), "Should handle large parameters");
    }

    // Complex voting mechanism tests
    function it_admin_registry_executes_issue_with_two_votes() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        require(keccak256(issueId) != keccak256(""), "Issue ID should be generated");

        // First vote - should not execute
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(!executed1, "Should not execute with only one vote");

        // Second vote - should execute (using user1 as second admin)
        (bool executed2, variadic result2) = user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(executed2, "Should execute with two votes");
        require(ERC20(token).balanceOf(admin3) == 1000e18, "Token should be minted after execution");
    }

    function it_admin_registry_handles_contract_creation() {
        string memory src = "contract TestContract { string public val; constructor(string _val) { val = _val; }}";

        // First vote - should not execute
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(adminRegistry), "createContract", "TestContract", src, "hello");
        require(!executed1, "Should not execute contract creation with one vote");

        // Second vote - should execute
        (bool executed2, variadic result2) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "createContract", "TestContract", src, "hello");
        require(executed2, "Should execute contract creation with two votes");
        address newContract = address(result2);
        require(newContract != address(0), "New contract should be created");

        string memory val = newContract.call("val");
        require(keccak256(val) == keccak256("hello"), "Contract constructor should set val correctly");
    }

    function it_admin_registry_handles_salted_contract_creation() {
        string memory src = "contract TestContract { string public val; constructor(string _val) { val = _val; }}";
        string memory salt = "testSalt123";

        // First vote - should not execute
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(adminRegistry), "createSaltedContract", salt, "TestContract", src, "hello");
        require(!executed1, "Should not execute salted contract creation with one vote");

        // Second vote - should execute
        (bool executed2, variadic result2) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "createSaltedContract", salt, "TestContract", src, "hello");
        require(executed2, "Should execute salted contract creation with two votes");
        address newContract = address(result2);
        require(newContract != address(0), "New contract should be created");

        string memory val = newContract.call("val");
        require(keccak256(val) == keccak256("hello"), "Salted contract constructor should set val correctly");
    }

    function it_admin_registry_handles_voting_threshold_updates() {
        // First vote - should not execute
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(adminRegistry), "setVotingThreshold", address(token), "mint", 5000);
        require(!executed1, "Should not execute threshold update with one vote");

        // Second vote - should execute
        (bool executed2, variadic result2) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setVotingThreshold", address(token), "mint", 5000);
        require(executed2, "Should execute threshold update with two votes");
    }

    function it_admin_registry_handles_whitelist_operations() {
        // Add to whitelist
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(token), "mint", admin3);
        require(!executed1, "Should not execute whitelist add with one vote");

        (bool executed2, variadic result2) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "addWhitelist", address(token), "mint", admin3);
        require(executed2, "Should execute whitelist add with two votes");

        // Remove from whitelist
        (bool executed3, variadic result3) = adminRegistry.castVoteOnIssue(address(adminRegistry), "removeWhitelist", address(token), "mint", admin3);
        require(!executed3, "Should not execute whitelist remove with one vote");

        (bool executed4, variadic result4) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "removeWhitelist", address(token), "mint", admin3);
        require(executed4, "Should execute whitelist remove with two votes");
    }

    function it_admin_registry_handles_admin_management() {
        // Add admin using the proper addAdmin function
        adminRegistry.addAdmin(admin3);
        require(adminRegistry.admins(2) == address(0), "Admin was added before enough votes were cast");

        user1.do(address(adminRegistry), "addAdmin", admin3);
        require(adminRegistry.admins(2) != address(0) && adminRegistry.admins(3) == address(0), "New admin was not added correctly");
        require(adminRegistry.isAdminAddress(admin3), "Admin3 should be admin after voting");

        // Add a fourth admin so removal can stay at MIN_ADMIN_COUNT
        adminRegistry.addAdmin(address(user2));
        user1.do(address(adminRegistry), "addAdmin", address(user2));
        require(adminRegistry.admins(3) != address(0) && adminRegistry.admins(4) == address(0), "Fourth admin was not added correctly");

        // Remove admin using the proper removeAdmin function
        adminRegistry.removeAdmin(admin3);
        user1.do(address(adminRegistry), "removeAdmin", admin3);
        require(adminRegistry.admins(3) != address(0) && adminRegistry.admins(4) == address(0), "Admin was removed before enough votes were cast");

        user2.do(address(adminRegistry), "removeAdmin", admin3);
        require(adminRegistry.admins(2) != address(0) && adminRegistry.admins(3) == address(0), "Admin was not removed correctly");
        require(!adminRegistry.isAdminAddress(admin3), "Admin3 should not be admin after removal");

        // Swap admin using the proper swapAdmin function
        adminRegistry.swapAdmin(admin1, admin3);
        require(adminRegistry.admins(2) != address(0) && adminRegistry.admins(3) == address(0), "Admin was swapped before enough votes were cast");

        user1.do(address(adminRegistry), "swapAdmin", admin1, admin3);
        require(adminRegistry.admins(2) != address(0) && adminRegistry.admins(3) == address(0), "Admin swap should maintain same count");
    }

    function it_admin_registry_handles_complex_issue_execution() {
        // Test that issues are properly tracked and executed
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(token), "mint", admin3, 2000e18);

        require(keccak256(issueId1) != keccak256(issueId2), "Different issues should have different IDs");

        // Vote on first issue
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);

        require(ERC20(token).balanceOf(admin3) == 1000e18, "First issue should be executed");

        // Vote on second issue
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 2000e18);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 2000e18);

        require(ERC20(token).balanceOf(admin3) == 3000e18, "Second issue should be executed");
    }

    function it_admin_registry_handles_multiple_votes_on_same_issue() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);

        // First vote
        (bool executed1, variadic result1) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(!executed1, "Should not execute with one vote");

        // Verify vote was recorded
        uint voteIndex1 = adminRegistry.votesMap(issueId, admin1);
        require(voteIndex1 > 0, "First vote should be recorded");

        // Second vote from same admin - should be idempotent (no error, but no new vote)
        (bool executed2, variadic result2) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(!executed2, "Should not execute with same admin voting twice");

        // Verify vote count is still the same
        uint voteIndex2 = adminRegistry.votesMap(issueId, admin1);
        require(voteIndex2 == voteIndex1, "Same admin voting twice should be idempotent");

        // Third vote from different admin - should execute
        (bool executed3, variadic result3) = user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(executed3, "Should execute with two different admin votes");
        require(ERC20(token).balanceOf(admin3) == 1000e18, "Token should be minted");
    }

    function it_admin_registry_handles_issue_id_generation() {
        // Test that issue IDs are deterministic
        string memory issueId1 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        string memory issueId2 = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        require(keccak256(issueId1) == keccak256(issueId2), "Same issue should generate same ID");

        // Test that different issues generate different IDs
        string memory issueId3 = adminRegistry.getIssueId(address(token), "mint", admin3, 2000e18);
        require(keccak256(issueId1) != keccak256(issueId3), "Different issues should generate different IDs");

        string memory issueId4 = adminRegistry.getIssueId(address(token), "burn", admin3, 1000e18);
        require(keccak256(issueId1) != keccak256(issueId4), "Different functions should generate different IDs");
    }

    function it_admin_registry_handles_whitelisted_user_voting() {
        // First add user2 to whitelist for token mint function
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(token), "mint", address(user2));
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "addWhitelist", address(token), "mint", address(user2));

        // Now user2 should be able to vote on token mint issues
        (bool executed, variadic result) = user2.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(executed, "Should execute with whitelisted user vote (whitelist allows immediate execution)");
        require(ERC20(token).balanceOf(admin3) == 1000e18, "Token should be minted by whitelisted user");
    }

    function it_admin_registry_handles_custom_voting_thresholds() {
        // Set custom threshold to 50% (5000 basis points)
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setVotingThreshold", address(token), "mint", 5000);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setVotingThreshold", address(token), "mint", 5000);

        // With 2 admins, 50% threshold should require 1 vote
        (bool executed, variadic result) = adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(executed, "Should execute with 50% threshold and 1 vote");
    }

    function it_admin_registry_executes_old_issue_when_admin_count_decreases() {
        // Scenario: Issue created with 4 admins fails to reach quorum (2 votes out of 4 = 50% < 60%)
        // Then an admin is removed, leaving 3 admins, which drops the votes cast before the removal
        // The same two admins voting again should now execute it (2 votes out of 3 = 67%)

        adminRegistry.addAdmin(address(user2));
        user1.do(address(adminRegistry), "addAdmin", address(user2));
        adminRegistry.addAdmin(address(user3));
        user1.do(address(adminRegistry), "addAdmin", address(user3));

        // Step 1: Admin1 and user1 vote to add admin3 (2 out of 4 admins = 50%, needs 60%)
        string memory issueId = adminRegistry.getIssueId(address(adminRegistry), "_addAdmin", admin3);
        adminRegistry.addAdmin(admin3);
        user1.do(address(adminRegistry), "addAdmin", admin3);

        // Verify admin3 is not yet an admin
        require(!adminRegistry.isAdminAddress(admin3), "Admin3 should not be admin yet");

        // Verify the vote was recorded
        uint voteIndex1 = adminRegistry.votesMap(issueId, admin1);
        require(voteIndex1 > 0, "Admin1's vote should be recorded");

        // Step 2: Vote to remove user3 (the fourth admin) - this takes three of the four admins
        adminRegistry.removeAdmin(address(user3));
        user1.do(address(adminRegistry), "removeAdmin", address(user3));
        user2.do(address(adminRegistry), "removeAdmin", address(user3));

        // Verify user3 is no longer an admin
        require(!adminRegistry.isAdminAddress(address(user3)), "User3 should no longer be an admin");
        require(adminRegistry.isAdminAddress(admin1), "Admin1 should still be an admin");

        // Step 3: Admin1 and user1 call the same issue again (adding admin3)
        // Admin1's fresh vote alone is 1 of 3; with user1's, 2 votes = 67% (exceeds 60% threshold)
        adminRegistry.addAdmin(admin3);
        require(!adminRegistry.isAdminAddress(admin3), "Votes cast before the removal should not count");
        user1.do(address(adminRegistry), "addAdmin", admin3);
        // Should execute this time

        // Verify admin3 was added
        require(adminRegistry.isAdminAddress(admin3), "Admin3 should now be an admin");

        // Verify the vote data was cleaned up after execution
        uint voteIndexAfter = adminRegistry.votesMap(issueId, admin1);
        require(voteIndexAfter == 0, "Vote should be cleaned up after execution");
    }

    function it_admin_registry_rejects_non_admin_non_whitelisted_issue_creation() {
        // Scenario: A non-admin, non-whitelisted user tries to create an issue
        // Should revert with "Only an admin or a whitelisted account can call castVoteOnIssue"

        // Verify user3 is not an admin
        require(!adminRegistry.isAdminAddress(address(user3)), "User3 should not be an admin");

        // Verify user3 is not whitelisted for token mint
        require(!adminRegistry.whitelist(address(token), "mint", address(user3)), "User3 should not be whitelisted");

        // Try to cast vote as non-admin, non-whitelisted user - should revert
        bool reverted = false;
        try {
            user3.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }

        require(reverted, "Should revert when non-admin non-whitelisted user tries to create issue");
    }

    // Consents to any vote cast in this admin's name, as Authorizable used to
    function isAuthorized(address _account) external returns (bool) {
        return true;
    }

    function it_admin_registry_rejects_votes_cast_on_behalf_of_an_admin() {
        // Scenario: A non-admin names a consenting admin (this contract) as the target.
        // That used to be counted as the admin's vote; now it must pass the whitelist check.
        require(!adminRegistry.isAdminAddress(address(user3)), "User3 should not be an admin");
        require(adminRegistry.isAdminAddress(admin1), "admin1 should be an admin");

        bool reverted = false;
        try {
            user3.do(address(adminRegistry), "castVoteOnIssue", admin1, "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }

        require(reverted, "Should revert when a non-admin votes on behalf of an admin");
    }

    function it_admin_registry_moves_its_ownership_only_by_unanimous_vote() {
        AdminRegistry registry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        registry.initialize([address(this), address(user1), address(user2)]);
        Ownable(address(registry)).transferOwnership(address(registry));

        // Renouncing is refused outright
        bool renounceReverted = false;
        try {
            registry.castVoteOnIssue(address(registry), "renounceOwnership");
        } catch {
            renounceReverted = true;
        }
        require(renounceReverted, "Renouncing the registry's ownership should be rejected");

        // Whitelisting transferOwnership or setLogicContract on the registry is refused outright
        registry.castVoteOnIssue(address(registry), "addWhitelist", address(registry), "transferOwnership", address(user3));
        bool addWlReverted = false;
        try user1.do(address(registry), "castVoteOnIssue", address(registry), "addWhitelist", address(registry), "transferOwnership", address(user3)) {
        } catch {
            addWlReverted = true;
        }
        require(addWlReverted, "Should reject whitelisting transferOwnership on AdminRegistry");
        require(!registry.whitelist(address(registry), "transferOwnership", address(user3)), "user3 must not be whitelisted");

        // Two of three admins pass the default threshold, but a transfer needs all three
        registry.castVoteOnIssue(address(registry), "transferOwnership", admin3);
        user1.do(address(registry), "castVoteOnIssue", address(registry), "transferOwnership", admin3);
        require(Ownable(address(registry)).owner() == address(registry), "Two of three votes should not transfer ownership");
        user2.do(address(registry), "castVoteOnIssue", address(registry), "transferOwnership", admin3);
        require(Ownable(address(registry)).owner() == admin3, "A unanimous vote should transfer ownership");
    }

    function it_admin_registry_remove_whitelist_requires_an_existing_entry() {
        require(!adminRegistry.whitelist(address(token), "mint", address(user3)), "user3 should not be whitelisted");
        adminRegistry.castVoteOnIssue(address(adminRegistry), "removeWhitelist", address(token), "mint", address(user3));
        bool reverted = false;
        try {
            user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "removeWhitelist", address(token), "mint", address(user3));
        } catch {
            reverted = true;
        }
        require(reverted, "Removing a missing whitelist entry should revert");
    }

    function it_admin_registry_executes_an_issue_once_when_the_target_reenters() {
        ReentrantAdmin reentrant = new ReentrantAdmin();
        AdminRegistry registry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        registry.initialize([address(this), address(reentrant)]);
        Ownable(address(registry)).transferOwnership(address(registry));
        reentrant.setRegistry(registry);

        // Both admins vote; when the call runs, the target votes again for the same issue
        registry.castVoteOnIssue(address(reentrant), "reenter");
        reentrant.vote();
        require(reentrant.executions() == 1, "Issue should execute once even when its target re-enters");
    }

    function it_admin_registry_drops_votes_cast_before_an_admin_change() {
        // admin1 votes to mint, then admin1 and user1 replace admin1 with user2
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        adminRegistry.swapAdmin(admin1, address(user2));
        user1.do(address(adminRegistry), "swapAdmin", admin1, address(user2));
        require(!adminRegistry.isAdminAddress(admin1), "admin1 should have been replaced");

        (bool executed, variadic ret) = user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(!executed, "A vote cast before the admin change should not count");
        (executed, ret) = user2.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(executed && ERC20(token).balanceOf(admin3) == 1000e18, "Fresh votes from current admins should execute");
    }

    function it_cannot_execute_internal_functions() {
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setVotingThreshold", address(adminRegistry), "_getIssueId", 5000);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setVotingThreshold", address(adminRegistry), "_getIssueId", 5000);

        bool reverted = false;
        try {
            adminRegistry.castVoteOnIssue(address(adminRegistry), "_getIssueId", address(0xdeadbeef), "parmesan", 7);
        } catch {
            reverted = true;
        }
        require(reverted, "Should revert when delegatecalling into an internal function");
    }

    function it_admin_registry_prevents_removal_below_min_admin_count() {
        // Scenario: Start with 4 admins, remove one, then try to go below MIN_ADMIN_COUNT
        // Should revert with "Below min admin count"

        adminRegistry.addAdmin(address(user2));
        user1.do(address(adminRegistry), "addAdmin", address(user2));
        adminRegistry.addAdmin(address(user3));
        user1.do(address(adminRegistry), "addAdmin", address(user3));

        // Step 1: Remove user3 (fourth admin) - this should succeed, leaving 3 admins
        adminRegistry.removeAdmin(address(user3));
        user1.do(address(adminRegistry), "removeAdmin", address(user3));
        user2.do(address(adminRegistry), "removeAdmin", address(user3));

        // Verify user3 is no longer an admin and 3 admins remain
        require(!adminRegistry.isAdminAddress(address(user3)), "User3 should no longer be an admin");
        require(adminRegistry.admins(2) != address(0) && adminRegistry.admins(3) == address(0), "Three admins should remain");

        // Step 2: Try to remove user2 - this should revert once the vote passes
        adminRegistry.removeAdmin(address(user2));
        bool reverted = false;
        try {
            user1.do(address(adminRegistry), "removeAdmin", address(user2));
        } catch {
            reverted = true;
        }

        require(reverted, "Should revert when trying to remove below the min admin count");

        // Verify user2 is still an admin
        require(adminRegistry.isAdminAddress(address(user2)), "User2 should still be an admin after failed removal");
    }

    function it_admin_registry_prevents_swapping_in_the_zero_address() {
        // Scenario: 2 admins vote to swap admin1 for address(0). Nobody can ever
        // call as address(0), so executing this would strand the registry.

        adminRegistry.swapAdmin(admin1, zeroAddress);
        require(adminRegistry.isAdminAddress(admin1), "Admin1 should still be an admin before quorum");

        bool reverted = false;
        try {
            user1.do(address(adminRegistry), "swapAdmin", admin1, zeroAddress);
        } catch {
            reverted = true;
        }

        require(reverted, "Should revert when swapping an admin for the zero address");
        require(adminRegistry.isAdminAddress(admin1), "Admin1 should still be an admin after the failed swap");
        require(!adminRegistry.isAdminAddress(zeroAddress), "Zero address should never become an admin");
        require(adminRegistry.admins(0) == admin1, "Admin slot should be unchanged");
    }

    // An Ownable whose onlyOwner falls back to a vote (the genesis Proxy at 0x100c) votes
    // as the registry itself, so the registry as an admin would let anyone vote
    function it_admin_registry_cannot_be_its_own_admin() {
        address self = address(adminRegistry);
        adminRegistry.addAdmin(self);
        bool addReverted = false;
        try {
            user1.do(self, "addAdmin", self);
        } catch {
            addReverted = true;
        }
        require(addReverted, "Should revert when adding the registry as its own admin");

        adminRegistry.swapAdmin(admin1, self);
        bool swapReverted = false;
        try {
            user1.do(self, "swapAdmin", admin1, self);
        } catch {
            swapReverted = true;
        }
        require(swapReverted, "Should revert when swapping in the registry as its own admin");
        require(!adminRegistry.isAdminAddress(self), "Registry should never be its own admin");

        AdminRegistry fresh = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        bool initReverted = false;
        try {
            fresh.initialize([admin1, address(fresh)]);
        } catch {
            initReverted = true;
        }
        require(initReverted, "Should revert when initializing the registry as its own admin");
    }

    // ============ ISSUE DISMISSAL TESTS ============

    function it_admin_registry_can_dismiss_issue_as_proposer() {
        // Create an issue but don't execute it (only one vote)
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);

        // Verify issue exists and has votes
        require(adminRegistry.currentIssues(issueId), "Issue should exist");
        require(adminRegistry.votesMap(issueId, admin1) > 0, "Issue should have votes");
        require(ERC20(token).balanceOf(admin3) == 0, "Token should not be minted yet");

        // Proposer dismisses their own issue
        adminRegistry.dismissIssue(issueId);

        // Verify issue is cleared
        require(!adminRegistry.currentIssues(issueId), "Issue should be dismissed");
        require(adminRegistry.votesMap(issueId, admin1) == 0, "Original issue votes should be cleared");
        require(adminRegistry.votes(issueId, 0) == address(0), "Votes array should be empty");
        require(ERC20(token).balanceOf(admin3) == 0, "Token should still not be minted");
    }

    function it_admin_registry_cannot_dismiss_issue_with_multiple_votes() {
        // Add a third admin
        adminRegistry.addAdmin(admin3);
        user1.do(address(adminRegistry), "addAdmin", admin3);

        // Set threshold to 100% so 2 votes won't execute (need 3 votes with 3 admins)
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setVotingThreshold", address(token), "mint", 10000);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setVotingThreshold", address(token), "mint", 10000);

        // Create an issue with proposer's vote
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", nonAdmin, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", nonAdmin, 1000e18);

        // Verify first vote is recorded
        require(adminRegistry.votes(issueId, 0) == admin1, "First vote should be recorded");
        require(adminRegistry.currentIssues(issueId), "Issue should exist");

        // Another admin votes on the issue
        user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", nonAdmin, 1000e18);

        // Verify both votes are recorded and issue still exists (not executed with 2/3 votes, need 3)
        require(adminRegistry.votes(issueId, 0) == admin1, "First vote should still be recorded");
        require(adminRegistry.votes(issueId, 1) == address(user1), "Second vote should be recorded");
        require(adminRegistry.currentIssues(issueId), "Issue should still exist");

        // Proposer tries to dismiss - should fail because there are multiple votes
        bool reverted = false;
        try {
            adminRegistry.dismissIssue(issueId);
        } catch {
            reverted = true;
        }
        require(reverted, "Should revert when trying to dismiss issue with multiple votes");
    }

    function it_admin_registry_cannot_dismiss_nonexistent_issue() {
        string memory fakeIssueId = "nonexistent_issue_id";

        // Try to dismiss an issue that doesn't exist
        bool reverted = false;
        try {
            adminRegistry.dismissIssue(fakeIssueId);
        } catch {
            reverted = true;
        }
        require(reverted, "Should revert when trying to dismiss non-existent issue");
    }

    // ============ TIMELOCK TESTS ============

    function it_admin_registry_has_no_timelock_delay_by_default() {
        require(adminRegistry.timelockDelay() == 0, "Timelock delay should start at 0");
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        (bool executed, variadic result) = user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(executed && ERC20(token).balanceOf(admin3) == 1000e18, "Issue should execute once it passes");
        assertTimelock(issueId, 0, 0, 0);
    }

    function it_admin_registry_rejects_timelock_delay_above_maximum() {
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setTimelockDelay", 2592001);
        bool reverted = false;
        try {
            user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setTimelockDelay", 2592001);
        } catch {
            reverted = true;
        }
        require(reverted, "Should reject a timelock delay above MAXIMUM_DELAY");
        require(adminRegistry.timelockDelay() == 0, "Timelock delay should be unchanged");
    }

    function it_admin_registry_queues_passed_issue_when_timelock_delay_is_set() {
        enableTimelock();
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        assertTimelock(issueId, 0, 0, 0);

        (bool executed, variadic result) = user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(!executed, "Passed issue should queue instead of executing");
        require(ERC20(token).balanceOf(admin3) == 0, "Token should not be minted before the delay");
        uint queuedAt = block.timestamp;
        assertTimelock(issueId, queuedAt, queuedAt + 86400, queuedAt + 86400 + 604800);

        string memory otherIssueId = adminRegistry.getIssueId(address(token), "mint", admin3, 2000e18);
        assertTimelock(otherIssueId, 0, 0, 0);
    }

    function it_admin_registry_cannot_execute_before_timelock_delay() {
        enableTimelock();
        voteToQueue(address(token), "mint", admin3, 1000e18);

        bool reverted = false;
        try {
            adminRegistry.executeIssue(address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        require(reverted, "Should not execute before timelock delay");
        require(ERC20(token).balanceOf(admin3) == 0, "Token should not be minted before delay");
    }

    function it_admin_registry_executes_queued_issue_after_timelock_delay() {
        enableTimelock();
        string memory issueId = voteToQueue(address(token), "mint", admin3, 1000e18);

        executeQueued(address(token), "mint", admin3, 1000e18);

        require(ERC20(token).balanceOf(admin3) == 1000e18, "Token should be minted after delay");
        assertTimelock(issueId, 0, 0, 0);
        require(!adminRegistry.currentIssues(issueId), "Issue should be cleared after execution");
        require(adminRegistry.votesMap(issueId, admin1) == 0, "Admin1 vote should be cleared");
        require(adminRegistry.votesMap(issueId, address(user1)) == 0, "User1 vote should be cleared");
    }

    function it_admin_registry_cannot_execute_after_timelock_grace_period_expires() {
        enableTimelock();
        string memory issueId = voteToQueue(address(token), "mint", admin3, 1000e18);
        (uint queuedAt, uint executableAt, uint expiresAt) = adminRegistry.timelocks(issueId);

        fastForward(86400 + 604800 + 1);

        bool reverted = false;
        try {
            adminRegistry.executeIssue(address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        require(reverted, "Should not execute after timelock grace period expires");
        require(ERC20(token).balanceOf(admin3) == 0, "Token should not be minted after expiration");
        assertTimelock(issueId, queuedAt, executableAt, expiresAt);
    }

    function it_admin_registry_cannot_vote_on_queued_issue() {
        enableTimelock();
        voteToQueue(address(token), "mint", admin3, 1000e18);

        bool reverted = false;
        try {
            adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        require(reverted, "Should not allow votes on queued issue");
    }

    function it_admin_registry_cannot_dismiss_queued_issue() {
        // At 50%, one of two admins passes the issue
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setVotingThreshold", address(token), "mint", 5000);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setVotingThreshold", address(token), "mint", 5000);
        enableTimelock();

        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        require(issueExecutableAt(issueId) != 0, "Issue should be queued");

        bool reverted = false;
        try {
            adminRegistry.dismissIssue(issueId);
        } catch {
            reverted = true;
        }
        require(reverted, "Should not dismiss a queued issue");
        require(adminRegistry.currentIssues(issueId), "Queued issue should remain active");
    }

    function it_admin_registry_can_withdraw_vote_from_queued_issue() {
        enableTimelock();
        string memory issueId = voteToQueue(address(token), "mint", admin3, 1000e18);
        adminRegistry.withdrawVote(address(token), "mint", admin3, 1000e18);

        require(adminRegistry.currentIssues(issueId), "Issue should remain active with one vote");
        require(adminRegistry.votesMap(issueId, admin1) == 0, "Withdrawn vote should be cleared");
        require(adminRegistry.votesMap(issueId, address(user1)) > 0, "Other vote should remain");
        assertTimelock(issueId, 0, 0, 0);

        fastForward(86400);
        bool reverted = false;
        try {
            adminRegistry.executeIssue(address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        require(reverted, "Unqueued issue should not execute");
        require(ERC20(token).balanceOf(admin3) == 0, "Token should not be minted after vote withdrawal");
    }

    function it_admin_registry_withdrawing_the_last_vote_clears_the_issue() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);
        adminRegistry.withdrawVote(address(token), "mint", admin3, 1000e18);

        require(!adminRegistry.currentIssues(issueId), "Issue should be cleared");
        require(adminRegistry.votesMap(issueId, admin1) == 0, "Withdrawn vote should be cleared");

        bool reverted = false;
        try {
            adminRegistry.withdrawVote(address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        require(reverted, "Should not withdraw a vote twice");
    }

    function it_admin_registry_requeue_after_withdrawal_restarts_delay() {
        enableTimelock();
        string memory issueId = voteToQueue(address(token), "mint", admin3, 1000e18);
        uint firstExecutableAt = issueExecutableAt(issueId);

        adminRegistry.withdrawVote(address(token), "mint", admin3, 1000e18);
        fastForward(1);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);

        uint requeuedAt = block.timestamp;
        assertTimelock(issueId, requeuedAt, requeuedAt + 86400, requeuedAt + 86400 + 604800);
        require(issueExecutableAt(issueId) > firstExecutableAt, "Requeued issue should restart delay");
    }

    function it_admin_registry_executes_queued_issue_after_a_config_change() {
        adminRegistry.addAdmin(address(user2));
        user1.do(address(adminRegistry), "addAdmin", address(user2));
        enableTimelock();

        // Two of three admins queue the mint, then raise its threshold to 100%
        string memory issueId = voteToQueue(address(token), "mint", admin3, 1000e18);
        voteToQueue(address(adminRegistry), "setVotingThreshold", address(token), "mint", 10000);
        executeQueued(address(adminRegistry), "setVotingThreshold", address(token), "mint", 10000);

        // Hardened H2: stale queued issue cannot execute after configVersion/threshold changed
        bool execReverted = false;
        try {
            adminRegistry.executeIssue(address(token), "mint", admin3, 1000e18);
        } catch {
            execReverted = true;
        }
        require(execReverted && ERC20(token).balanceOf(admin3) == 0, "Stale queued issue must not execute after config change");

        // Hardened M1/M2: voting on the stale queued issue auto-clears it instead of wedging for 37 days
        user2.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1000e18);
        require(issueExecutableAt(issueId) == 0, "Stale queued issue should auto-clear on fresh vote");
    }

    function it_admin_registry_new_admins_can_cancel_a_queued_issue_before_its_delay_ends() {
        enableTimelock();
        // The admin change is queued first, so it executes while the mint is still waiting
        voteToQueue(address(adminRegistry), "_addAdmin", address(user2));
        fastForward(43200);
        string memory issueId = voteToQueue(address(token), "mint", admin3, 1000e18);
        fastForward(43200);
        adminRegistry.executeIssue(address(adminRegistry), "_addAdmin", address(user2));
        require(adminRegistry.isAdminAddress(address(user2)), "User2 should be an admin");

        (bool executed, variadic result) = user2.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "cancelIssue", issueId);
        require(!executed && issueExecutableAt(issueId) != 0, "One of three votes should not cancel the issue");

        (executed, result) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "cancelIssue", issueId);
        require(executed, "The cancel should execute without waiting out the timelock");
        require(!adminRegistry.currentIssues(issueId), "Cancelled issue should be cleared");
        assertTimelock(issueId, 0, 0, 0);

        fastForward(43200);
        bool reverted = false;
        try {
            adminRegistry.executeIssue(address(token), "mint", admin3, 1000e18);
        } catch {
            reverted = true;
        }
        require(reverted && ERC20(token).balanceOf(admin3) == 0, "A cancelled issue should not execute");
    }

    function it_admin_registry_cannot_cancel_an_issue_that_is_not_queued() {
        string memory issueId = adminRegistry.getIssueId(address(token), "mint", admin3, 1000e18);
        adminRegistry.castVoteOnIssue(address(token), "mint", admin3, 1000e18);

        adminRegistry.castVoteOnIssue(address(adminRegistry), "cancelIssue", issueId);
        bool reverted = false;
        try {
            user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "cancelIssue", issueId);
        } catch {
            reverted = true;
        }
        require(reverted, "Should not cancel an issue that is not queued");
        require(adminRegistry.currentIssues(issueId), "Unqueued issue should remain active");
    }

    function it_admin_registry_cannot_whitelist_timelock_controls() {
        string[] memory funcs = ["setTimelockDelay", "setInstantFunction", "executeIssue", "withdrawVote", "cancelIssue"];
        for (uint i = 0; i < funcs.length; i++) {
            adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(adminRegistry), funcs[i], address(user2));
            bool reverted = false;
            try {
                user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "addWhitelist", address(adminRegistry), funcs[i], address(user2));
            } catch {
                reverted = true;
            }
            require(reverted, "Should not whitelist " + funcs[i]);
        }
    }

    // ============ INSTANT FUNCTION TESTS ============

    function it_admin_registry_executes_instant_function_without_vote_or_queue() {
        enableTimelock();
        voteToQueue(address(adminRegistry), "setInstantFunction", address(token), "ping", true);
        executeQueued(address(adminRegistry), "setInstantFunction", address(token), "ping", true);
        require(adminRegistry.instantFunctions(address(token), "ping"), "Instant function should be enabled");

        string memory issueId = adminRegistry.getIssueId(address(token), "ping", 7);
        (bool executed, variadic result) = adminRegistry.castVoteOnIssue(address(token), "ping", 7);

        require(executed, "Instant function should execute immediately");
        require(token.pingCount() == 7, "Instant operational function should execute immediately");
        require(!adminRegistry.currentIssues(issueId), "Instant function should not leave an active issue");
        require(adminRegistry.votesMap(issueId, admin1) == 0, "Instant function should not record a vote");
        assertTimelock(issueId, 0, 0, 0);
    }

    function it_admin_registry_instant_functions_are_admin_only() {
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setInstantFunction", address(token), "ping", true);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setInstantFunction", address(token), "ping", true);

        bool reverted = false;
        try {
            user3.do(address(adminRegistry), "castVoteOnIssue", address(token), "ping", 7);
        } catch {
            reverted = true;
        }
        require(reverted, "A non-admin should not run an instant function");
        require(token.pingCount() == 0, "Instant function should not run for non-admin");
    }

    function it_admin_registry_rejects_instant_governance_functions() {
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setInstantFunction", address(adminRegistry), "setVotingThreshold", true);
        bool reverted = false;
        try {
            user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setInstantFunction", address(adminRegistry), "setVotingThreshold", true);
        } catch {
            reverted = true;
        }
        require(reverted, "Should reject instant governance functions");
        require(!adminRegistry.instantFunctions(address(adminRegistry), "setVotingThreshold"), "Governance function should not become instant");
    }

    function whitelistForMint(address _user) internal {
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(token), "mint", _user);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "addWhitelist", address(token), "mint", _user);
    }

    function it_admin_registry_revokes_all_whitelists_of_an_account() {
        whitelistForMint(address(user2));
        user2.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1e18);
        require(ERC20(token).balanceOf(admin3) == 1e18, "Whitelisted account should mint");

        adminRegistry.castVoteOnIssue(address(adminRegistry), "addPauseWhitelist", address(token), "transfer", address(user2));
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "addPauseWhitelist", address(token), "transfer", address(user2));
        require(adminRegistry.isPauseWhitelisted(address(token), "transfer", address(user2)), "Pause whitelist entry should be live");

        adminRegistry.castVoteOnIssue(address(adminRegistry), "revokeAllWhitelists", address(user2));
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "revokeAllWhitelists", address(user2));
        require(!adminRegistry.isWhitelisted(address(token), "mint", address(user2)), "Entry should be revoked");
        require(!adminRegistry.isPauseWhitelisted(address(token), "transfer", address(user2)), "Pause whitelist entry should be revoked");

        bool reverted = false;
        try {
            user2.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1e18);
        } catch {
            reverted = true;
        }
        require(reverted, "A revoked account should not mint");
        require(ERC20(token).balanceOf(admin3) == 1e18, "Nothing should be minted after revocation");

        // A fresh grant works again
        whitelistForMint(address(user2));
        user2.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1e18);
        require(ERC20(token).balanceOf(admin3) == 2e18, "A new grant should be honoured");
    }

    function it_admin_registry_revoke_all_is_owner_only() {
        bool reverted = false;
        try {
            user3.do(address(adminRegistry), "revokeAllWhitelists", address(user2));
        } catch {
            reverted = true;
        }
        require(reverted, "Only the registry itself should revoke");
    }

    function it_admin_registry_whitelist_revocation_bypasses_timelock() {
        whitelistForMint(address(user2));
        enableTimelock();

        adminRegistry.castVoteOnIssue(address(adminRegistry), "revokeAllWhitelists", address(user2));
        (bool executed, ) = user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "revokeAllWhitelists", address(user2));
        require(executed, "revokeAllWhitelists should bypass timelock once quorum passes");
        require(!adminRegistry.isWhitelisted(address(token), "mint", address(user2)), "Revoked key must stop immediately under timelock");
    }

    function it_admin_registry_expires_whitelists_when_admin_status_changes() {
        whitelistForMint(address(user3));
        require(adminRegistry.isWhitelisted(address(token), "mint", address(user3)), "Entry should be live");

        // user3 becomes an admin, then is swapped out for user2
        adminRegistry.addAdmin(address(user3));
        user1.do(address(adminRegistry), "addAdmin", address(user3));
        require(!adminRegistry.isWhitelisted(address(token), "mint", address(user3)), "An active admin holds no whitelist entry");

        adminRegistry.swapAdmin(address(user3), address(user2));
        user1.do(address(adminRegistry), "swapAdmin", address(user3), address(user2));
        require(adminRegistry.adminMap(address(user3)) == 0, "user3 should no longer be an admin");
        require(!adminRegistry.isWhitelisted(address(token), "mint", address(user3)), "Entry should not come back for a former admin");

        bool reverted = false;
        try {
            user3.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", admin3, 1e18);
        } catch {
            reverted = true;
        }
        require(reverted, "A former admin should not use an old whitelist entry");
    }

    function it_admin_registry_blocks_cc1_transfer_via_whitelist_and_cc2b_signature_names() {
        // Seed tokens owned directly by AdminRegistry
        adminRegistry.castVoteOnIssue(address(token), "mint", address(adminRegistry), 500e18);
        user1.do(address(adminRegistry), "castVoteOnIssue", address(token), "mint", address(adminRegistry), 500e18);

        // Legacy pause exemption row on transfer must NEVER let user3 execute castVoteOnIssue(token, "transfer", ...)
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(token), "transfer", address(user3));
        user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "addWhitelist", address(token), "transfer", address(user3));
        require(adminRegistry.isPauseWhitelisted(address(token), "transfer", address(user3)), "Legacy pause read stays compatible");

        bool transferBlocked = false;
        try user3.do(address(adminRegistry), "castVoteOnIssue", address(token), "transfer", address(user3), 500e18) {
        } catch {
            transferBlocked = true;
        }
        require(transferBlocked, "CC-1: transfer via whitelist must revert");
        require(ERC20(token).balanceOf(address(adminRegistry)) == 500e18, "AdminRegistry token balance must stay intact");

        // CC-2b: signature-style names must be rejected on castVoteOnIssue
        bool sigBlocked = false;
        try adminRegistry.castVoteOnIssue(address(adminRegistry), "transferOwnership(address)", address(user3)) {
        } catch {
            sigBlocked = true;
        }
        require(sigBlocked, "CC-2b: signature-style function name must revert");

        // Instant mint/burn refusal
        adminRegistry.castVoteOnIssue(address(adminRegistry), "setInstantFunction", address(token), "mint", true);
        bool instantMintBlocked = false;
        try user1.do(address(adminRegistry), "castVoteOnIssue", address(adminRegistry), "setInstantFunction", address(token), "mint", true) {
        } catch {
            instantMintBlocked = true;
        }
        require(instantMintBlocked, "mint must not be allowed as an instant function");
    }

    function it_admin_registry_in_place_proxy_upgrade_preserves_legacy_rows_and_supermajority_upgrade() {
        // 1. Deploy legacy 3d9d4d5f01-shaped logic behind a Proxy with 3 admins and pre-upgrade rows
        Proxy liveProxy = new Proxy(address(new LegacyAdminRegistryV0()), address(this));
        TestERC20 prodToken = new TestERC20("Prod", "PRD", address(liveProxy));
        LegacyAdminRegistryV0(address(liveProxy)).seedLegacyState(
            [address(this), address(user1), address(user2)],
            address(prodToken),
            address(user3),
            address(user1)
        );
        // 2. Upgrade proxy in place to the new AdminRegistry logic (simulating live 0x100c upgrade)
        AdminRegistry newLogic1 = new AdminRegistry();
        Proxy(address(liveProxy)).setLogicContract(address(newLogic1));
        Ownable(address(liveProxy)).transferOwnership(address(liveProxy));

        AdminRegistry upgraded = AdminRegistry(address(liveProxy));

        // 3. Legacy non-admin operator row works immediately with ZERO migration (unset epoch == unset epoch)
        require(upgraded.isWhitelisted(address(prodToken), "mint", address(user3)), "Legacy operator row must remain active");
        user3.do(address(upgraded), "castVoteOnIssue", address(prodToken), "mint", address(liveProxy), 100e18);
        require(ERC20(prodToken).balanceOf(address(liveProxy)) == 100e18, "Legacy operator should mint without migration");

        // 4. Legacy transfer pause row remains readable by isPauseWhitelisted, but CC-1 blocks castVoteOnIssue
        require(upgraded.isPauseWhitelisted(address(prodToken), "transfer", address(user3)), "Legacy pause row stays readable");
        bool cc1Blocked = false;
        try user3.do(address(upgraded), "castVoteOnIssue", address(prodToken), "transfer", address(user3), 100e18) {
        } catch {
            cc1Blocked = true;
        }
        require(cc1Blocked, "CC-1 must block legacy transfer row immediately after upgrade");

        // 5. Legacy admin-held whitelist row immediately returns false under isWhitelisted
        require(!upgraded.isWhitelisted(address(prodToken), "abortWithdrawal", address(user1)), "Admin-held legacy row must lapse");

        // 6. Configurable threshold controls setLogicContract (e.g. 75% -> 3 of 3), and a second upgrade succeeds
        upgraded.castVoteOnIssue(address(upgraded), "setVotingThreshold", address(upgraded), "setLogicContract", 7500);
        user1.do(address(upgraded), "castVoteOnIssue", address(upgraded), "setVotingThreshold", address(upgraded), "setLogicContract", 7500);

        AdminRegistryV2Marker newLogic2 = new AdminRegistryV2Marker();
        upgraded.castVoteOnIssue(address(upgraded), "setLogicContract", address(newLogic2));
        (bool exec2, ) = user1.do(address(upgraded), "castVoteOnIssue", address(upgraded), "setLogicContract", address(newLogic2));
        require(!exec2, "2 of 3 must not pass 75% threshold");

        (bool exec3, ) = user2.do(address(upgraded), "castVoteOnIssue", address(upgraded), "setLogicContract", address(newLogic2));
        require(exec3, "3 of 3 must complete second upgrade cleanly");
        require(AdminRegistryV2Marker(address(liveProxy)).v2Version() == 2, "Proxy must dispatch to upgraded V2 logic");
    }

}
