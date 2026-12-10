import "../../concrete/User/UserRegistryPolicy.sol";

contract Describe_UserRegistryPolicy {
    UserRegistry registry;

    constructor() {
    }

    function beforeAll() public {
        registry = new UserRegistry(address(0), address(this));
        registry.setLogicContract(address(new UserRegistryPolicy()));
    }

    function beforeEach() public {
    }

    function it_accepts_letters_digits_and_underscores() public {
        require(registry.canCreateUser("alice", address(this)), "alice");
        require(registry.canCreateUser("Bob_42", address(this)), "Bob_42");
        require(registry.canCreateUser("_x", address(this)), "_x");
        require(registry.canCreateUser("9lives", address(this)), "9lives");
        require(registry.canCreateUser("Blockapps", address(this)), "the reserved prefix is case-sensitive");
        require(registry.canCreateUser("Block", address(this)), "a prefix of BlockApps is not reserved");
    }

    function it_rejects_empty_and_reserved_names() public {
        require(!registry.canCreateUser("", address(this)), "empty");
        require(!registry.canCreateUser("BlockApps", address(this)), "BlockApps");
        require(!registry.canCreateUser("BlockAppsX", address(this)), "BlockAppsX");
        require(!registry.canCreateUser("BlockApps_MercataBridge", address(this)), "BlockApps_MercataBridge");
    }

    function it_rejects_other_characters() public {
        require(!registry.canCreateUser("BlockApps-MercataBridge", address(this)), "dash after the prefix");
        require(!registry.canCreateUser("portal-deployer", address(this)), "dash");
        require(!registry.canCreateUser("a@b", address(this)), "at sign");
        require(!registry.canCreateUser("history@BlockApps", address(this)), "history@");
        require(!registry.canCreateUser("a.b", address(this)), "dot");
        require(!registry.canCreateUser("a b", address(this)), "space");
        require(!registry.canCreateUser("a'b", address(this)), "quote");
        require(!registry.canCreateUser("café", address(this)), "non-ASCII");
    }

    function it_creates_an_allowed_user_for_its_owner() public {
        address userAddr = registry.createUser("policy_user");
        require(userAddr == registry.deriveUserAddress("policy_user"), "user address");
        require(User(userAddr).owner() == address(this), "the new user belongs to its creator");
    }

    function it_refuses_to_create_a_rejected_user() public {
        try registry.createUser("BlockApps-MercataBridge") {
            revert("BlockApps-MercataBridge should be rejected");
        } catch {
        }
    }
}
