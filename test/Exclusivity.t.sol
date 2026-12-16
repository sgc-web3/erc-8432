// SPDX-License-Identifier: CC0-1.0
pragma solidity ^0.8.20;

import {TestBase} from "./TestBase.sol";
import {IPAssetRegistry} from "../src/IPAssetRegistry.sol";
import {IIPAssetRegistry} from "../src/interfaces/IIPAssetRegistry.sol";
import {ITermsRegistry} from "../src/interfaces/ITermsRegistry.sol";
import {VmExt, MockERC721, GasGriefingERC721} from "./IPAssetRegistry.t.sol";
import {
    LicenseTerms,
    RightsSummary,
    Ternary,
    FeeModel,
    RegistrationParams,
    AssetTokenization,
    AgreementParams,
    AgreementTokenization,
    ASSET_TYPE_IMAGE,
    EXCLUSIVE_NONE,
    EXCLUSIVE_DECLARED,
    EXCLUSIVE_ASSET_WIDE,
    EXCLUSIVITY_CONFLICT
} from "../src/interfaces/IPAssetTypes.sol";

/// @title ExclusivityTest
/// @notice Tests for `LicenseTerms.exclusive`: the three values, the
///         `ASSET_WIDE` conflict rules, and what does and does not release
///         the block.
contract ExclusivityTest is TestBase {
    VmExt internal constant vmx = VmExt(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    IPAssetRegistry internal reg;

    function setUp() public {
        reg = new IPAssetRegistry();
    }

    // ---- helpers --------------------------------------------------------

    function _terms(uint8 exclusive) internal pure returns (LicenseTerms memory t) {
        t.revocable = true;
        t.exclusive = exclusive;
    }

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA201);

    /// @dev Registers an asset owned by this test contract.
    function _asset(bytes32 salt) internal returns (bytes32) {
        RegistrationParams memory p;
        p.salt = salt;
        p.owner = address(this);
        p.assetType = ASSET_TYPE_IMAGE;
        p.tokenization = AssetTokenization.NONE;
        p.metadataURI = "ipfs://manifest";
        p.contentHash = salt;
        return reg.register(p);
    }

    /// @dev Registers and attaches an offer. `variant` makes two offers with
    ///      the same exclusivity different terms. `expiry == 0` means none.
    function _offer(bytes32 assetId, uint8 exclusive, uint64 expiry, uint8 variant)
        internal
        returns (bytes32 termsId)
    {
        return _offer(assetId, exclusive, expiry, variant, true);
    }

    function _offer(bytes32 assetId, uint8 exclusive, uint64 expiry, uint8 variant, bool revocable)
        internal
        returns (bytes32 termsId)
    {
        LicenseTerms memory t = _terms(exclusive);
        t.revocable = revocable;
        t.expiry = expiry;
        t.jurisdictionScope = bytes32(uint256(variant));
        termsId = reg.registerTerms(t);
        reg.attachTerms(assetId, termsId, "");
    }

    function _offer(bytes32 assetId, uint8 exclusive) internal returns (bytes32) {
        return _offer(assetId, exclusive, 0, 0);
    }

    function _acquire(bytes32 assetId, bytes32 termsId, address who) internal returns (bytes32) {
        vmx.prank(who);
        return reg.acquireAgreement(assetId, termsId, "", bytes32(0));
    }

    /// @dev Owner grant (this contract is the owner).
    function _grant(bytes32 assetId, bytes32 termsId, address who) internal returns (bytes32) {
        AgreementParams memory p;
        p.assetId = assetId;
        p.termsId = termsId;
        p.party = who;
        p.agreementTokenization = AgreementTokenization.NONE;
        return reg.createAgreement(p);
    }

    function _expectConflict() internal {
        vmx.expectRevert(
            abi.encodeWithSelector(IIPAssetRegistry.HookDenied.selector, EXCLUSIVITY_CONFLICT)
        );
    }

    function _canLicenseReason(bytes32 assetId, bytes32 termsId, address who)
        internal
        view
        returns (bool ok, bytes32 reason)
    {
        return reg.canLicense(assetId, termsId, who, "", bytes32(0));
    }

    // ---- A. Values and encoding ----------------------------------------

    function test_RegisterTerms_AcceptsEveryDefinedValue() public {
        reg.registerTerms(_terms(EXCLUSIVE_NONE));
        reg.registerTerms(_terms(EXCLUSIVE_DECLARED));
        reg.registerTerms(_terms(EXCLUSIVE_ASSET_WIDE));
    }

    function test_RegisterTerms_RejectsUnknownValue_3() public {
        vmx.expectRevert(abi.encodeWithSelector(ITermsRegistry.UnknownExclusivity.selector, uint8(3)));
        reg.registerTerms(_terms(3));
    }

    function test_RegisterTerms_RejectsUnknownValue_255() public {
        vmx.expectRevert(abi.encodeWithSelector(ITermsRegistry.UnknownExclusivity.selector, uint8(255)));
        reg.registerTerms(_terms(255));
    }

    function testFuzz_RegisterTerms_RejectsEveryValueAbove2(uint8 exclusive) public {
        vm.assume(exclusive > EXCLUSIVE_ASSET_WIDE);
        vmx.expectRevert(abi.encodeWithSelector(ITermsRegistry.UnknownExclusivity.selector, exclusive));
        reg.registerTerms(_terms(exclusive));
    }

    function test_RegisterTerms_RejectedValueStoresNothing() public {
        LicenseTerms memory t = _terms(3);
        bytes32 termsId = keccak256(abi.encode(t));
        try reg.registerTerms(t) {
            revert("expected revert");
        } catch {}
        assertFalse(reg.termsExists(termsId));
    }

    function test_GetTerms_ReturnsStoredExclusiveValue() public {
        bytes32 none = reg.registerTerms(_terms(EXCLUSIVE_NONE));
        bytes32 declared = reg.registerTerms(_terms(EXCLUSIVE_DECLARED));
        bytes32 assetWide = reg.registerTerms(_terms(EXCLUSIVE_ASSET_WIDE));
        assertEqU(reg.getTerms(none).exclusive, EXCLUSIVE_NONE);
        assertEqU(reg.getTerms(declared).exclusive, EXCLUSIVE_DECLARED);
        assertEqU(reg.getTerms(assetWide).exclusive, EXCLUSIVE_ASSET_WIDE);
    }

    /// @dev 0 and 1 encode exactly like false and true, so a termsId does not
    ///      change when `exclusive` moves from bool to uint8.
    function test_Encoding_UintZeroAndOneMatchBool() public pure {
        assertEqB32(
            keccak256(abi.encode(_boolTerms(false))),
            keccak256(abi.encode(_terms(EXCLUSIVE_NONE)))
        );
        assertEqB32(
            keccak256(abi.encode(_boolTerms(true))),
            keccak256(abi.encode(_terms(EXCLUSIVE_DECLARED)))
        );
    }

    /// @dev Canonical encoding vector 3: the terms of vector 2 with
    ///      `exclusive = ASSET_WIDE`.
    function test_RegisterTerms_CanonicalEncodingVector_AssetWide() public {
        LicenseTerms memory terms;
        terms.expiry = 2_000_000_000;
        terms.duration = 31_536_000;
        terms.transferable = true;
        terms.revocable = true;
        terms.exclusive = EXCLUSIVE_ASSET_WIDE;
        terms.jurisdictionScope =
            0x1111111111111111111111111111111111111111111111111111111111111111;
        terms.rights = RightsSummary({
            commercialUse: Ternary.YES,
            derivativesAllowed: Ternary.NO,
            attributionRequired: Ternary.YES,
            feeModel: FeeModel.ONE_TIME
        });
        terms.uri = "ipfs://terms";
        terms.contentHash =
            0x2222222222222222222222222222222222222222222222222222222222222222;
        terms.termsType =
            0x3333333333333333333333333333333333333333333333333333333333333333;
        terms.rightsData = hex"010203";

        bytes32 expected =
            0xe275d206293e5347f74893537f97e75d28893a64d78d1a228ec1e4de9506e2f8;
        assertEqU(abi.encode(terms).length, 640);
        assertEqB32(keccak256(abi.encode(terms)), expected);
        assertEqB32(reg.registerTerms(terms), expected);
    }

    // ---- B. Conflict matrix ---------------------------------------------

    // Rule 1: a blocking ASSET_WIDE agreement blocks every new agreement.

    function test_AssetWide_BlocksSecondAssetWide_Acquire() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE, 0, 1);
        bytes32 y = _offer(a, EXCLUSIVE_ASSET_WIDE, 0, 2);
        bytes32 first = _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), first);
        _expectConflict();
        _acquire(a, y, BOB);
    }

    function test_AssetWide_BlocksNormalLicense_Acquire() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        _acquire(a, x, ALICE);
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_AssetWide_BlocksDeclaredLicense_Acquire() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 d = _offer(a, EXCLUSIVE_DECLARED);
        _acquire(a, x, ALICE);
        _expectConflict();
        _acquire(a, d, BOB);
    }

    function test_AssetWide_BlocksOwnerGrant() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        _acquire(a, x, ALICE);
        _expectConflict();
        _grant(a, n, BOB);
    }

    function test_OwnerGrantedAssetWide_BlocksAcquire() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 first = _grant(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), first);
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_AssetWide_BlocksSameLicenseeAgain() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        _acquire(a, x, ALICE);
        _expectConflict();
        _acquire(a, x, ALICE);
    }

    // Rule 2: any blocking agreement blocks a new ASSET_WIDE agreement.

    function test_Normal_BlocksNewAssetWide_Acquire() public {
        bytes32 a = _asset("a");
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        _acquire(a, n, BOB);
        _expectConflict();
        _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), bytes32(0));
    }

    function test_Normal_BlocksNewAssetWide_OwnerGrant() public {
        bytes32 a = _asset("a");
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        _acquire(a, n, BOB);
        _expectConflict();
        _grant(a, x, ALICE);
    }

    function test_Declared_BlocksNewAssetWide() public {
        bytes32 a = _asset("a");
        bytes32 d = _offer(a, EXCLUSIVE_DECLARED);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        _acquire(a, d, BOB);
        _expectConflict();
        _acquire(a, x, ALICE);
    }

    /// @dev A finite normal license ending at 1100 blocks until then.
    function test_FiniteNormal_BlocksAssetWide_UntilItsExpiry() public {
        vmx.warp(1_000);
        bytes32 a = _asset("a");
        bytes32 n = _offer(a, EXCLUSIVE_NONE, 1_100, 0);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        _acquire(a, n, BOB);

        vmx.warp(1_099);
        _expectConflict();
        _acquire(a, x, ALICE);

        vmx.warp(1_100);
        bytes32 id = _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), id);
    }

    // Not enforced: NONE and DECLARED may overlap with each other.

    function test_NoneAndDeclared_OverlapFreely() public {
        bytes32 a = _asset("a");
        bytes32 n1 = _offer(a, EXCLUSIVE_NONE, 0, 1);
        bytes32 n2 = _offer(a, EXCLUSIVE_NONE, 0, 2);
        bytes32 d1 = _offer(a, EXCLUSIVE_DECLARED, 0, 1);
        bytes32 d2 = _offer(a, EXCLUSIVE_DECLARED, 0, 2);
        bytes32[4] memory ids = [
            _acquire(a, n1, ALICE),
            _acquire(a, n2, BOB),
            _acquire(a, d1, CAROL),
            _grant(a, d2, address(0xD0D))
        ];
        for (uint256 i = 0; i < 4; i++) {
            assertTrue(reg.isAgreementActive(ids[i]), "overlap must stay active");
        }
        assertEqB32(reg.exclusiveAgreementOf(a), bytes32(0));
    }

    // Scope: one asset only.

    function test_Conflict_DoesNotAffectOtherAsset() public {
        bytes32 a = _asset("a");
        bytes32 b = _asset("b");
        bytes32 xa = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 xb = _offer(b, EXCLUSIVE_ASSET_WIDE);
        _acquire(a, xa, ALICE);
        bytes32 other = _acquire(b, xb, BOB);
        assertEqB32(reg.exclusiveAgreementOf(b), other);
    }

    function test_Conflict_IgnoresJurisdictionScope() public {
        bytes32 a = _asset("a");
        LicenseTerms memory jp = _terms(EXCLUSIVE_ASSET_WIDE);
        jp.jurisdictionScope = keccak256("JP");
        LicenseTerms memory us = _terms(EXCLUSIVE_ASSET_WIDE);
        us.jurisdictionScope = keccak256("US");
        bytes32 jpId = reg.registerTerms(jp);
        bytes32 usId = reg.registerTerms(us);
        reg.attachTerms(a, jpId, "");
        reg.attachTerms(a, usId, "");
        _acquire(a, jpId, ALICE);
        _expectConflict();
        _acquire(a, usId, BOB);
    }

    // A refused creation leaves no trace.

    function test_Conflict_CreatesNothing() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);
        uint256 count = reg.agreementCountOf(a);

        try reg.acquireAgreement(a, n, "", bytes32(0)) {
            revert("expected revert");
        } catch {}

        assertEqU(reg.agreementCountOf(a), count);
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
    }

    // The pre-flight hook agrees with the write.

    function test_CanLicense_ReportsConflict_ExactlyWhenWriteReverts() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);

        (bool ok, bytes32 reason) = _canLicenseReason(a, x, ALICE);
        assertTrue(ok, "free asset must be licensable");
        assertEqB32(reason, bytes32(0));

        _acquire(a, x, ALICE);

        (ok, reason) = _canLicenseReason(a, n, BOB);
        assertFalse(ok);
        assertEqB32(reason, EXCLUSIVITY_CONFLICT);
        (ok, reason) = _canLicenseReason(a, x, BOB);
        assertFalse(ok);
        assertEqB32(reason, EXCLUSIVITY_CONFLICT);
    }

    function test_CanLicense_NeverReportsConflict_WhenNoRuleApplies() public {
        bytes32 a = _asset("a");
        bytes32 n1 = _offer(a, EXCLUSIVE_NONE, 0, 1);
        bytes32 n2 = _offer(a, EXCLUSIVE_NONE, 0, 2);
        _acquire(a, n1, ALICE);
        (bool ok, bytes32 reason) = _canLicenseReason(a, n2, BOB);
        assertTrue(ok);
        assertEqB32(reason, bytes32(0));
    }

    // ---- C. What releases the block ------------------------------------

    function test_Expiry_ReleasesAssetWideHolder() public {
        vmx.warp(1_000);
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE, 1_100, 0);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        vmx.warp(1_099);
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, BOB);

        vmx.warp(1_100);
        assertEqB32(reg.exclusiveAgreementOf(a), bytes32(0));
        bytes32 next = _acquire(a, n, BOB);
        assertTrue(reg.isAgreementActive(next));
    }

    function test_Perpetual_NeverReleasesByTime() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        vmx.warp(4_000_000_000);
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_RevokeAgreement_ReleasesAssetWideHolder() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        reg.revokeAgreement(holder, "revoked");
        assertEqB32(reg.exclusiveAgreementOf(a), bytes32(0));
        assertTrue(reg.isAgreementActive(_acquire(a, n, BOB)));
    }

    function test_RevokeAgreement_ReleasesNormalLicense() public {
        bytes32 a = _asset("a");
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 normal = _acquire(a, n, BOB);

        reg.revokeAgreement(normal, "revoked");
        bytes32 id = _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), id);
    }

    /// @dev This test contract deployed the registry, so it is the admin.
    function test_ForceRevoke_ReleasesNonRevocableHolder() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE, 0, 0, false);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        try reg.revokeAgreement(holder, "owner") {
            revert("ordinary revocation must fail");
        } catch {}
        assertEqB32(reg.exclusiveAgreementOf(a), holder);

        reg.forceRevokeAgreement(holder, "court-order");
        assertEqB32(reg.exclusiveAgreementOf(a), bytes32(0));
        assertTrue(reg.isAgreementActive(_acquire(a, n, BOB)));
    }

    function test_DeniedRevocation_KeepsTheBlock() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        vmx.prank(BOB); // not the owner
        try reg.revokeAgreement(holder, "stranger") {
            revert("a stranger must not revoke");
        } catch {}

        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, CAROL);
    }

    /// @dev Revoking one agreement twice (ordinary, then forced) must count once.
    function test_DoubleRevocation_DoesNotCountTwice() public {
        bytes32 a = _asset("a");
        bytes32 n1 = _offer(a, EXCLUSIVE_NONE, 0, 1);
        bytes32 n2 = _offer(a, EXCLUSIVE_NONE, 0, 2);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 first = _acquire(a, n1, BOB);
        bytes32 second = _acquire(a, n2, CAROL);

        reg.revokeAgreement(first, "r1");
        reg.forceRevokeAgreement(first, "r1-again");

        _expectConflict(); // the second license still blocks
        _acquire(a, x, ALICE);

        reg.revokeAgreement(second, "r2");
        bytes32 id = _acquire(a, x, ALICE); // and now nothing does
        assertEqB32(reg.exclusiveAgreementOf(a), id);
    }

    /// @dev Revoking an expired license frees nothing that another license holds.
    function test_RevokingExpiredLicense_ReleasesNothingElse() public {
        vmx.warp(1_000);
        bytes32 a = _asset("a");
        bytes32 shortLived = _offer(a, EXCLUSIVE_NONE, 1_050, 1);
        bytes32 perpetual = _offer(a, EXCLUSIVE_NONE, 0, 2);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 old = _acquire(a, shortLived, BOB);
        bytes32 keeper = _acquire(a, perpetual, CAROL);

        vmx.warp(1_060); // `old` has expired but was never revoked
        reg.revokeAgreement(old, "cleanup");

        _expectConflict(); // `keeper` still blocks
        _acquire(a, x, ALICE);

        reg.revokeAgreement(keeper, "done");
        assertEqB32(reg.exclusiveAgreementOf(a), bytes32(0));
        bytes32 id = _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), id);
    }

    function test_RevokedAssetWideHolder_IsNotReturnedAndNotBlocking() public {
        bytes32 a = _asset("a");
        bytes32 x1 = _offer(a, EXCLUSIVE_ASSET_WIDE, 0, 1);
        bytes32 x2 = _offer(a, EXCLUSIVE_ASSET_WIDE, 0, 2);
        bytes32 first = _acquire(a, x1, ALICE);
        reg.revokeAgreement(first, "revoked");
        bytes32 second = _acquire(a, x2, BOB);
        assertEqB32(reg.exclusiveAgreementOf(a), second);
        assertFalse(reg.isAgreementActive(first));
    }

    // ---- D. What does not release the block ----------------------------

    /// @dev Owner grant bound to an ERC-721 token; the licensee is its holder.
    function _grantToToken(bytes32 assetId, bytes32 termsId, address collection, uint256 tokenId)
        internal
        returns (bytes32)
    {
        AgreementParams memory p;
        p.assetId = assetId;
        p.termsId = termsId;
        p.agreementTokenization = AgreementTokenization.ERC721;
        p.agreementCollection = collection;
        p.agreementTokenId = tokenId;
        return reg.createAgreement(p);
    }

    function test_FrozenAssetWideHolder_StillBlocks_AndIsReturned() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        reg.freezeAgreement(holder, "dispute");
        assertTrue(!reg.isAgreementActive(holder), "frozen means inactive");
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_UnfreezingHolder_RestoresActivity_AndItIsStillTheOnlyOne() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        reg.freezeAgreement(holder, "dispute");
        try reg.acquireAgreement(a, n, "", bytes32(0)) {
            revert("a frozen holder must still block");
        } catch {}
        reg.unfreezeAgreement(holder, "resolved");

        assertTrue(reg.isAgreementActive(holder));
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        assertEqU(reg.agreementCountOf(a), 1);
    }

    function test_FrozenNormalLicense_StillBlocksAssetWide() public {
        bytes32 a = _asset("a");
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 normal = _acquire(a, n, BOB);

        reg.freezeAgreement(normal, "dispute");
        _expectConflict();
        _acquire(a, x, ALICE);
    }

    function test_BurnedToken_HolderStaysBlocking() public {
        MockERC721 nft = new MockERC721();
        nft.mint(ALICE, 7);
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _grantToToken(a, x, address(nft), 7);
        assertTrue(reg.isAgreementActive(holder));

        nft.burn(7);
        assertTrue(!reg.isAgreementActive(holder), "no holder means inactive");
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_Remint_ReactivatesTheSameAgreement_NoSecondOne() public {
        MockERC721 nft = new MockERC721();
        nft.mint(ALICE, 7);
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _grantToToken(a, x, address(nft), 7);

        nft.burn(7);
        try reg.acquireAgreement(a, n, "", bytes32(0)) {
            revert("a burned token must still block");
        } catch {}

        nft.mint(BOB, 7);
        assertTrue(reg.isAgreementActive(holder));
        assertEqU(reg.agreementCountOf(a), 1);
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
    }

    function test_FailingOwnerOf_StillBlocks_AndCheckDoesNotCallIt() public {
        GasGriefingERC721 nft = new GasGriefingERC721();
        nft.mint(ALICE, 7);
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _grantToToken(a, x, address(nft), 7);

        nft.setGrief(true); // ownerOf now burns all gas
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        (bool ok, bytes32 reason) = _canLicenseReason(a, n, BOB);
        assertFalse(ok);
        assertEqB32(reason, EXCLUSIVITY_CONFLICT);
    }

    function test_DetachingTerms_DoesNotRelease() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        reg.detachTerms(a, x);
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        assertTrue(reg.isAgreementActive(holder));
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_AssetOwnershipTransfer_DoesNotRelease() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        reg.transferOwnership(a, address(0xBEEF));
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, BOB);
    }

    function test_AgreementTransfer_DoesNotRelease() public {
        bytes32 a = _asset("a");
        LicenseTerms memory t = _terms(EXCLUSIVE_ASSET_WIDE);
        t.transferable = true;
        bytes32 x = reg.registerTerms(t);
        reg.attachTerms(a, x, "");
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        vmx.prank(ALICE);
        reg.transferAgreement(holder, BOB);
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        _expectConflict();
        _acquire(a, n, CAROL);
    }

    function test_AssetFreezeAndUnfreeze_DoesNotRelease() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        bytes32 holder = _acquire(a, x, ALICE);

        reg.freezeAsset(a, "audit");
        assertEqB32(reg.exclusiveAgreementOf(a), holder);
        assertTrue(reg.isAgreementActive(holder), "asset freeze leaves agreements active");
        reg.unfreezeAsset(a, "done");

        _expectConflict();
        _acquire(a, n, BOB);
    }

    // ---- E. Bookkeeping and cost ---------------------------------------

    /// @dev The allowed corner case (§7.1): revoking the agreement that set
    ///      `until` early can keep refusing an ASSET_WIDE request, but never
    ///      past that agreement's own end. Times: day 0 = 1000, one day = 100.
    function test_EarlyRevocation_MayBlockUntilItsOwnEnd_NeverLonger() public {
        vmx.warp(1_000);
        bytes32 a = _asset("a");
        bytes32 long_ = _offer(a, EXCLUSIVE_NONE, 2_000, 1); // ends day 10, revocable
        bytes32 short_ = _offer(a, EXCLUSIVE_NONE, 1_200, 2, false); // ends day 2, not revocable
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 longId = _acquire(a, long_, BOB);
        _acquire(a, short_, CAROL);

        vmx.warp(1_100); // day 1
        reg.revokeAgreement(longId, "early");

        vmx.warp(1_300); // day 3: the short agreement has ended, nothing is valid
        _expectConflict(); // allowed: refused until day 10
        _acquire(a, x, ALICE);

        vmx.warp(2_000); // day 10
        bytes32 id = _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), id);
    }

    /// @dev Same set-up, but the short agreement is also revoked: exact answer.
    function test_EarlyRevocation_OfEveryFiniteLicense_ReleasesImmediately() public {
        vmx.warp(1_000);
        bytes32 a = _asset("a");
        bytes32 long_ = _offer(a, EXCLUSIVE_NONE, 2_000, 1);
        bytes32 short_ = _offer(a, EXCLUSIVE_NONE, 1_200, 2);
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 longId = _acquire(a, long_, BOB);
        bytes32 shortId = _acquire(a, short_, CAROL);

        vmx.warp(1_100);
        reg.revokeAgreement(longId, "early");
        reg.revokeAgreement(shortId, "early");

        vmx.warp(1_300);
        bytes32 id = _acquire(a, x, ALICE);
        assertEqB32(reg.exclusiveAgreementOf(a), id);
    }

    /// @dev Two conflicting acquisitions in one transaction: the first wins.
    function test_SameTransaction_SecondConflictingAcquisitionFails() public {
        bytes32 a = _asset("a");
        bytes32 x = _offer(a, EXCLUSIVE_ASSET_WIDE);
        bytes32 n = _offer(a, EXCLUSIVE_NONE);
        (bool ok1,) = _canLicenseReason(a, x, address(this));
        (bool ok2,) = _canLicenseReason(a, n, address(this));
        assertTrue(ok1 && ok2, "both pre-flights are favourable");

        ExclusivityRacer racer = new ExclusivityRacer();
        (bool firstOk, bool secondOk) = racer.race(reg, a, x, n);
        assertTrue(firstOk, "first acquisition succeeds");
        assertTrue(!secondOk, "second acquisition is refused");
        assertEqU(reg.agreementCountOf(a), 1);
    }

    function _fill(bytes32 assetId, bytes32 termsId, uint256 count) internal returns (bytes32 first) {
        for (uint256 i = 0; i < count; i++) {
            bytes32 id = _acquire(assetId, termsId, address(uint160(0x10000 + i)));
            if (i == 0) first = id;
        }
    }

    /// @dev One earlier agreement versus 1,000: the check, a creation and a
    ///      revocation cost about the same, so nothing loops over agreements.
    function test_Gas_DoesNotGrowWithAgreementCount() public {
        bytes32 small = _asset("small");
        bytes32 big = _asset("big");
        bytes32 xs = _offer(small, EXCLUSIVE_ASSET_WIDE, 0, 1);
        bytes32 ns = _offer(small, EXCLUSIVE_NONE, 0, 2);
        bytes32 xb = _offer(big, EXCLUSIVE_ASSET_WIDE, 0, 1);
        bytes32 nb = _offer(big, EXCLUSIVE_NONE, 0, 2);
        bytes32 firstSmall = _fill(small, ns, 1);
        bytes32 firstBig = _fill(big, nb, 1_000);

        uint256 g = gasleft();
        reg.canLicense(small, xs, ALICE, "", bytes32(0));
        uint256 checkSmall = g - gasleft();
        g = gasleft();
        reg.canLicense(big, xb, ALICE, "", bytes32(0));
        uint256 checkBig = g - gasleft();

        vmx.prank(ALICE);
        g = gasleft();
        reg.acquireAgreement(small, ns, "", bytes32(0));
        uint256 createSmall = g - gasleft();
        vmx.prank(ALICE);
        g = gasleft();
        reg.acquireAgreement(big, nb, "", bytes32(0));
        uint256 createBig = g - gasleft();

        g = gasleft();
        reg.revokeAgreement(firstSmall, "r");
        uint256 revokeSmall = g - gasleft();
        g = gasleft();
        reg.revokeAgreement(firstBig, "r");
        uint256 revokeBig = g - gasleft();

        assertTrue(checkBig <= checkSmall + 5_000, "check grows with count");
        assertTrue(createBig <= createSmall + 30_000, "creation grows with count");
        assertTrue(revokeBig <= revokeSmall + 30_000, "revocation grows with count");
    }

    // ---- bool-shaped copy of LicenseTerms, to prove encoding equivalence --

    struct BoolTerms {
        uint64 expiry;
        uint64 duration;
        bool transferable;
        bool revocable;
        bool sublicensable;
        bool exclusive;
        bytes32 jurisdictionScope;
        RightsSummary rights;
        string uri;
        bytes32 contentHash;
        bytes32 termsType;
        bytes rightsData;
    }

    function _boolTerms(bool exclusive) internal pure returns (BoolTerms memory t) {
        t.revocable = true;
        t.exclusive = exclusive;
    }
}

/// @dev Makes two acquisitions in one transaction.
contract ExclusivityRacer {
    function race(IPAssetRegistry reg, bytes32 assetId, bytes32 first, bytes32 second)
        external
        returns (bool firstOk, bool secondOk)
    {
        try reg.acquireAgreement(assetId, first, "", bytes32(0)) {
            firstOk = true;
        } catch {}
        try reg.acquireAgreement(assetId, second, "", bytes32(0)) {
            secondOk = true;
        } catch {}
    }
}
