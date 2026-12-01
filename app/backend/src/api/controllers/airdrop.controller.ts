import { Request, Response, NextFunction } from "express";
import RestStatus from "http-status-codes";
import { claimAirdrop, getAirdrop } from "../services/airdrop.service";

class AirdropController {
  static async getAirdrop(req: Request, res: Response, next: NextFunction): Promise<void> {
    try {
      const result = await getAirdrop(req.accessToken, req.address);
      res.status(RestStatus.OK).json(result);
    } catch (error) {
      next(error);
    }
  }

  static async claim(req: Request, res: Response, next: NextFunction): Promise<void> {
    try {
      const result = await claimAirdrop(req.accessToken, req.address as string);
      res.status(RestStatus.OK).json(result);
    } catch (error) {
      next(error);
    }
  }
}

export default AirdropController;
