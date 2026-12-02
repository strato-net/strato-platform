import { Router } from "express";
import authHandler from "../middleware/authHandler";
import AirdropController from "../controllers/airdrop.controller";

const router = Router();

router.get("/", authHandler.authorizeRequest(), AirdropController.getAirdrop);
router.post("/claim", authHandler.authorizeRequest({ allowWalletAuth: true }), AirdropController.claim);

export default router;
